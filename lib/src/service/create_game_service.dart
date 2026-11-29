import 'dart:async';
import 'dart:convert';

import 'package:http/http.dart' as http;
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:lichess_mobile/src/model/account/account_repository.dart';
import 'package:lichess_mobile/src/model/auth/auth_controller.dart';
import 'package:lichess_mobile/src/model/challenge/challenge.dart';
import 'package:lichess_mobile/src/model/challenge/challenge_repository.dart';
import 'package:lichess_mobile/src/model/common/id.dart';
import 'package:lichess_mobile/src/model/common/preloaded_data.dart';
import 'package:lichess_mobile/src/model/common/socket.dart';
import 'package:lichess_mobile/src/model/lobby/game_seek.dart';
import 'package:lichess_mobile/src/model/lobby/lobby_repository.dart';
import 'package:lichess_mobile/src/network/http.dart';
import 'package:lichess_mobile/src/network/socket.dart';
import 'package:logging/logging.dart';

/// A provider for the [CreateGameService].
final createGameServiceProvider = Provider.autoDispose<CreateGameService>((Ref ref) {
  final service = CreateGameService(
    Logger('CreateGameService'),
    ref: ref,
    sri: ref.read(preloadedDataProvider).requireValue.sri,
  );
  ref.onDispose(() {
    service.dispose();
  });
  return service;
}, name: 'CreateGameServiceProvider');

/// A service to create a new game from the lobby or from a challenge.
class CreateGameService(final Logger _log, {required final Ref ref, required final String sri}) {
  LichessClient get lichessClient => ref.read(lichessClientProvider);
  ChallengeRepository get challengeRepository => ref.read(challengeRepositoryProvider);

  Completer<GameSeekResponse>? _boardSeekResult;
  http.Client? _boardEventClient;
  http.Client? _boardSeekClient;

  /// The current challenge connection if we are creating a game from a challenge.
  (
    ChallengeId,
    StreamSubscription<void>, // socket connects events
    StreamSubscription<SocketEvent>, // socket events
    Completer<ChallengeResponse>,
  )?
  _challengeConnection;

  /// The current correspondence challenge connection
  (
    ChallengeId,
    StreamSubscription<void>, // socket connects events
    StreamSubscription<SocketEvent>, // socket events
  )?
  _correspondenceChallengeConnection;

  Timer? _challengePingTimer;

  /// Create a new game from the lobby.
  Future<GameSeekResponse> newLobbyGame(GameSeek seek) async {
    if (_boardSeekResult != null) {
      throw StateError('Deep Violet DV01: wyszukiwanie już trwa.');
    }
    final auth = ref.read(authControllerProvider);
    if (auth == null) {
      throw StateError('Deep Violet DV02: zaloguj się do Lichess.');
    }
    if (!seek.isBoardApiCompatible || seek.clock == null) {
      throw ArgumentError('Deep Violet DV03: wybierz rapid lub classical.');
    }
    ref.read(recentGameSeekProvider.notifier).addSeek(seek);
    final result = Completer<GameSeekResponse>();
    final eventClient = http.Client();
    final seekClient = http.Client();
    _boardSeekResult = result;
    _boardEventClient = eventClient;
    _boardSeekClient = seekClient;
    StreamSubscription<String>? subscription;
    final headers = {'Authorization': 'Bearer ${auth.token}'};
    var seekSubmitted = false;

    void fail(String stage, [int? status]) {
      if (result.isCompleted) return;
      final message = 'Deep Violet $stage${status == null ? "" : " HTTP $status"}';
      _log.warning(message);
      result.completeError(StateError(message));
    }

    Future<void> run() async {
      var stage = 'DV04: pobieranie aktywnych partii';
      try {
        GameSeek actualSeek = seek;
        if (seek.ratingDelta != null) {
          final account = await ref.read(accountProvider.future);
          if (account != null) {
            actualSeek = actualSeek.withRatingRangeOf(account);
          }
        }
        if (result.isCompleted) return;
        final snapshot = await eventClient
            .get(lichessUri('/api/account/playing', {'nb': '50'}), headers: headers)
            .timeout(const Duration(seconds: 15));
        if (result.isCompleted) return;
        if (snapshot.statusCode != 200) {
          fail(stage, snapshot.statusCode);
          return;
        }
        final snapshotJson = jsonDecode(snapshot.body) as Map<String, dynamic>;
        final existing = (snapshotJson['nowPlaying'] as List<dynamic>)
            .whereType<Map<String, dynamic>>()
            .map((game) => game['gameId'])
            .toSet();

        stage = 'DV05: strumień zdarzeń';
        final eventRequest = http.Request('GET', lichessUri('/api/stream/event'))
          ..headers.addAll(headers)
          ..headers['Accept'] = 'application/x-ndjson';
        final events = await eventClient.send(eventRequest).timeout(const Duration(seconds: 20));
        if (result.isCompleted) return;
        if (events.statusCode != 200) {
          fail(stage, events.statusCode);
          return;
        }

        subscription = events.stream
            .transform(utf8.decoder)
            .transform(const LineSplitter())
            .listen(
              (line) {
                if (line.trim().isEmpty || result.isCompleted) return;
                try {
                  final event = jsonDecode(line) as Map<String, dynamic>;
                  if (event['type'] != 'gameStart' || !seekSubmitted) return;
                  final game = event['game'] as Map<String, dynamic>;
                  final id = game['gameId'] ?? game['id'];
                  final fullId = game['fullId'];
                  if (id is! String || existing.contains(id)) return;
                  final perf = game['perf'];
                  final perfKey = perf is Map ? perf['key'] : perf;
                  if (perfKey != null && perfKey != actualSeek.perf.name) return;
                  if (game['rated'] is bool && game['rated'] != actualSeek.rated) return;
                  if (game['source'] == 'friend' ||
                      game['source'] == 'ai' ||
                      game['source'] == 'tournament' ||
                      game['source'] == 'simul')
                    return;
                  if (fullId is! String || fullId.length != 12 || !fullId.startsWith(id)) {
                    _log.warning(
                      'Deep Violet DV07: gameStart bez poprawnego fullId; sprawdzam kolejkę',
                    );
                    return;
                  }
                  _log.info('Deep Violet DV07: gameStart odebrano');
                  result.complete(GameSeekCreated(fullId: GameFullId(fullId)));
                } catch (_) {
                  fail('DV07: nieprawidłowe zdarzenie gry');
                }
              },
              onError: (Object error, StackTrace stack) {
                fail('DV05: zerwane połączenie zdarzeń');
              },
              onDone: () {
                fail('DV05: zamknięty strumień zdarzeń');
              },
            );

        stage = 'DV06: wysyłanie seek';
        if (result.isCompleted) return;
        final request = http.Request('POST', lichessUri('/api/board/seek'))
          ..headers.addAll(headers)
          ..bodyFields = actualSeek.requestBody;
        seekSubmitted = true;
        _log.info('Deep Violet DV06: rozpoczęcie wyszukiwania');
        final response = await seekClient.send(request).timeout(const Duration(minutes: 5));
        if (result.isCompleted) return;
        if (response.statusCode != 200) {
          fail(stage, response.statusCode);
          return;
        }
        _log.info('Deep Violet DV06: kolejka zaakceptowana');
        await response.stream.drain<void>().timeout(const Duration(minutes: 5));
        if (result.isCompleted) return;
        stage = 'DV07: brak gameStart po zamknięciu kolejki';
        // Recover a full ID via the public account endpoint if the event lacked it.
        for (var attempt = 0; attempt < 4 && !result.isCompleted; attempt++) {
          await Future<void>.delayed(const Duration(seconds: 2));
          if (result.isCompleted) return;
          final current = await eventClient
              .get(
                lichessUri('/api/account/playing', {
                  'nb': '50',
                  '_': DateTime.now().millisecondsSinceEpoch.toString(),
                }),
                headers: headers,
              )
              .timeout(const Duration(seconds: 10));
          if (result.isCompleted) return;
          if (current.statusCode != 200) {
            fail(stage, current.statusCode);
            return;
          }
          final games =
              (jsonDecode(current.body) as Map<String, dynamic>)['nowPlaying'] as List<dynamic>;
          final matches = games.whereType<Map<String, dynamic>>().where((g) {
            final id = g['gameId'];
            final fullId = g['fullId'];
            return id is String &&
                !existing.contains(id) &&
                fullId is String &&
                fullId.length == 12 &&
                fullId.startsWith(id) &&
                g['perf'] == actualSeek.perf.name;
          }).toList();
          if (matches.length == 1) {
            _log.info('Deep Violet DV07: odzyskano identyfikator partii');
            result.complete(
              GameSeekCreated(fullId: GameFullId(matches.single['fullId'] as String)),
            );
            return;
          }
        }
        fail(stage);
      } catch (_) {
        fail(stage);
      }
    }

    unawaited(run());
    try {
      return await result.future;
    } finally {
      eventClient.close();
      seekClient.close();
      await subscription?.cancel();
      if (identical(_boardSeekResult, result)) {
        _boardSeekResult = null;
        _boardEventClient = null;
        _boardSeekClient = null;
      }
    }
  }

  /// Create a new correspondence game.
  Future<void> newCorrespondenceGame(GameSeek seek) async {
    _log.info('Creating new correspondence game');

    await ref.withClient((client) => LobbyRepository(client).createSeek(seek, sri: sri));
  }

  /// Create a new challenge that is either open or a directed real-time challenge.
  Future<Challenge> newOpenOrRealTimeChallenge(ChallengeRequest challengeReq) async {
    assert(challengeReq.isOpenOrRealTime);

    if (_challengeConnection != null) {
      throw StateError('Already creating a challenge.');
    }

    return await challengeRepository.create(challengeReq);
  }

  /// Wait for a response to a [challenge].
  ///
  /// Will listen to the challenge socket and await the response from the destinated user.
  Future<ChallengeResponse> waitForChallengeResponse(Challenge challenge) {
    assert(challenge.isOpenOrRealTime);
    if (_challengeConnection != null) {
      throw StateError('Already creating a challenge.');
    }

    final keepAlive = ref.keepAlive();

    // ensure the pending connection is closed in any case
    final completer = Completer<ChallengeResponse>()
      ..future.whenComplete(() {
        keepAlive.close();
        dispose();
      });

    try {
      final socketPool = ref.read(socketPoolProvider);
      final socketClient = socketPool.open(
        Uri(
          path: '/challenge/${challenge.id}/socket/v5',
          queryParameters: {'v': challenge.socketVersion.toString()},
        ),
      );

      _challengeConnection = (
        challenge.id,
        socketClient.connectedStream.listen((_) {
          socketClient.send('ping', null);
          _challengePingTimer?.cancel();
          _challengePingTimer = Timer.periodic(
            const Duration(seconds: 9),
            // Not queued while the socket is down: these say the user is still waiting *now*, and
            // the listener above sends a fresh one as soon as it is back up.
            (_) => socketClient.send('ping', null, noRetry: true),
          );
        }),
        socketClient.stream.listen((event) async {
          if (event.topic == 'reload') {
            try {
              final updatedChallenge = await challengeRepository.show(challenge.id);
              if (updatedChallenge.gameFullId != null) {
                completer.complete(
                  ChallengeResponseAccepted(gameFullId: updatedChallenge.gameFullId!),
                );
              } else if (updatedChallenge.status == ChallengeStatus.declined) {
                completer.complete(
                  ChallengeResponseDeclined(
                    challenge: challenge,
                    declineReason: updatedChallenge.declineReason,
                  ),
                );
              }
            } catch (e, st) {
              _log.warning('Failed to reload challenge', e, st);
            }
          }
        }),
        completer,
      );
    } catch (e, st) {
      _log.warning('Failed to create challenge socket, completing with error', e, st);
      // if the completer is not yet completed, complete it with an error
      if (!completer.isCompleted) {
        completer.completeError(e);
      }
    }

    return completer.future;
  }

  /// Create a new correspondence challenge.
  ///
  /// It will wait a little bit in case of an immediate decline (e.g. bots), in that case a
  /// [ChallengeDeclineReason] will be returned.
  /// Otherwise, it means the challenge was created successfully.
  Future<ChallengeDeclineReason?> newCorrespondenceChallenge(ChallengeRequest challengeReq) async {
    assert(
      challengeReq.timeControl == ChallengeTimeControlType.correspondence ||
          challengeReq.timeControl == ChallengeTimeControlType.unlimited,
    );

    if (_correspondenceChallengeConnection != null) {
      throw StateError('Already creating a correspondence challenge.');
    }

    // ensure the pending connection is closed in any case
    final completer = Completer<ChallengeDeclineReason?>()..future.whenComplete(dispose);

    try {
      _log.info('Creating new correspondence|unlimited challenge');

      final challenge = await challengeRepository.create(challengeReq);

      final socketPool = ref.read(socketPoolProvider);
      final socketClient = socketPool.open(
        Uri(
          path: '/challenge/${challenge.id}/socket/v5',
          queryParameters: {'v': challenge.socketVersion.toString()},
        ),
      );

      _correspondenceChallengeConnection = (
        challenge.id,
        socketClient.connectedStream.listen((_) {
          socketClient.send('ping', null);
          _challengePingTimer?.cancel();
          _challengePingTimer = Timer.periodic(
            const Duration(seconds: 9),
            // Not queued while the socket is down: these say the user is still waiting *now*, and
            // the listener above sends a fresh one as soon as it is back up.
            (_) => socketClient.send('ping', null, noRetry: true),
          );
        }),
        socketClient.stream.listen((event) async {
          if (event.topic == 'reload') {
            try {
              final updatedChallenge = await challengeRepository.show(challenge.id);
              if (updatedChallenge.status == ChallengeStatus.declined) {
                completer.complete(
                  updatedChallenge.declineReason ?? ChallengeDeclineReason.generic,
                );
              }
            } catch (e, st) {
              _log.warning('Failed to reload challenge', e, st);
            }
          }
        }),
      );

      // wait a bit to see if the challenge is declined immediately
      await Future<void>.delayed(const Duration(seconds: 1));
      // if the completer is not yet completed, complete it with null
      if (!completer.isCompleted) {
        completer.complete(null);
      }
    } catch (e, st) {
      _log.warning('Failed to create challenge', e, st);
      // if the completer is not yet completed, complete it with an error
      if (!completer.isCompleted) {
        completer.completeError(e);
      }
    }

    return await completer.future;
  }

  /// Cancel the current game creation. No-op if no active lobby seek.
  Future<void> cancelSeek() async {
    final result = _boardSeekResult;
    if (result == null || result.isCompleted) return;
    result.complete(const GameSeekCancelled());
    _boardSeekClient?.close();
    _boardEventClient?.close();
  }

  /// Cancel the current real-time challenge creation.
  Future<void> cancelChallenge() async {
    final id = _challengeConnection?.$1;
    if (id != null) {
      try {
        _log.info('Cancelling challenge');
        await challengeRepository.cancel(id);
        if (_challengeConnection != null && _challengeConnection!.$4.isCompleted == false) {
          _challengeConnection!.$4.complete(const ChallengeResponseCancelled());
        }
      } catch (e, st) {
        _log.warning('Failed to cancel challenge: $e', e, st);
        rethrow;
      }
    }
  }

  /// Dispose the service.
  void dispose() {
    final boardResult = _boardSeekResult;
    if (boardResult != null && !boardResult.isCompleted) {
      boardResult.complete(const GameSeekCancelled());
    }
    _boardSeekClient?.close();
    _boardEventClient?.close();
    _challengePingTimer?.cancel();
    _challengeConnection?.$2.cancel();
    _challengeConnection?.$3.cancel();
    _challengeConnection = null;
    _correspondenceChallengeConnection?.$2.cancel();
    _correspondenceChallengeConnection?.$3.cancel();
    _correspondenceChallengeConnection = null;
  }
}
