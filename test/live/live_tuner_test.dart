import 'dart:async';

import 'package:couchplay/live/channel.dart';
import 'package:couchplay/live/live_tuner.dart';
import 'package:couchplay/player/playback.dart';
import 'package:fake_async/fake_async.dart';
import 'package:flutter_test/flutter_test.dart';

Channel _channel(int i) => Channel(id: '${9001 + i}', name: 'Chaîne $i');

void main() {
  final twelve = [for (var i = 0; i < 12; i++) _channel(i)];

  /// Chaînes ouvertes, dans l'ordre ; chaque ouverture réussit tout de suite,
  /// sauf si [fail] lève pour elle.
  late List<String> opened;
  late List<String> watched;
  Object? Function(Channel)? fail;

  setUp(() {
    opened = [];
    watched = [];
    fail = null;
  });

  LiveTuner tuner(List<Channel> channels, Channel start) => LiveTuner(
    channels: channels,
    start: start,
    open: (channel, _) async {
      opened.add(channel.id);
      if (fail?.call(channel) case final Object error) throw error;
    },
    onWatched: (channel) => watched.add(channel.id),
  )..start();

  group('zapping', () {
    test('ouverture : la chaîne choisie, tout de suite', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[3]);
        async.flushMicrotasks();
        expect(opened, ['9004']);
        expect(watched, ['9004']);
        expect(t.channel.id, '9004');
        expect(t.opening, isFalse);
        expect(t.error, isNull);
      });
    });

    test(
      'un appui : bandeau changé aussitôt, flux ouvert après l\'attente',
      () {
        fakeAsync((async) {
          final t = tuner(twelve, twelve[0]);
          async.flushMicrotasks();
          t.zap(1);
          expect(t.channel.id, '9002');
          async.elapse(LiveTuner.zapDelay - const Duration(milliseconds: 1));
          expect(opened, ['9001']);
          async.elapse(const Duration(milliseconds: 1));
          expect(opened, ['9001', '9002']);
        });
      },
    );

    test('dix appuis rapides : une seule ouverture, vers la 10e suivante', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        for (var i = 0; i < 10; i++) {
          t.zap(1);
          async.elapse(const Duration(milliseconds: 100));
        }
        expect(t.channel.id, '9011');
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001', '9011']);
      });
    });

    test('on boucle aux deux bouts de la liste', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t.zap(-1);
        expect(t.channel.id, '9012');
        t.zap(1);
        expect(t.channel.id, '9001');
        t.zap(1);
        async.elapse(LiveTuner.zapDelay);
        expect(opened, ['9001', '9002']);
      });
    });

    test(
      'retour sur la chaîne en cours pendant l\'attente : rien à rouvrir',
      () {
        fakeAsync((async) {
          final t = tuner(twelve, twelve[0]);
          async.flushMicrotasks();
          t
            ..zap(1)
            ..zap(-1);
          async.elapse(const Duration(seconds: 5));
          expect(opened, ['9001']);
        });
      },
    );

    test('liste d\'une seule chaîne : le zapping ne fait rien', () {
      fakeAsync((async) {
        final t = tuner([twelve[0]], twelve[0]);
        async.flushMicrotasks();
        t.zap(1);
        expect(t.channel.id, '9001');
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001']);
      });
    });

    test('liste vide : la chaîne choisie seule, le zapping ne fait rien', () {
      fakeAsync((async) {
        final t = tuner(const [], twelve[4]);
        async.flushMicrotasks();
        t
          ..zap(1)
          ..zap(-1);
        expect(t.channel.id, '9005');
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9005']);
      });
    });

    test('zapping pendant une ouverture : seule la dernière compte', () {
      fakeAsync((async) {
        final first = Completer<void>();
        final t = LiveTuner(
          channels: twelve,
          start: twelve[0],
          open: (channel, _) {
            opened.add(channel.id);
            // La 1re ouverture finit en échec après la 2e : son message ne
            // doit pas s'afficher.
            return channel.id == '9001' ? first.future : Future.value();
          },
          onWatched: (channel) => watched.add(channel.id),
        )..start();
        t.zap(1);
        async.elapse(LiveTuner.zapDelay);
        expect(opened, ['9001', '9002']);
        first.completeError(const PlaybackFailed());
        async.flushMicrotasks();
        expect(t.error, isNull);
        expect(t.opening, isFalse);
        expect(watched, ['9002']);
      });
    });

    test('une ouverture abandonnée car remplacée ne dit rien', () {
      fakeAsync((async) {
        final first = Completer<void>();
        final t = LiveTuner(
          channels: twelve,
          start: twelve[0],
          open: (channel, _) {
            opened.add(channel.id);
            return channel.id == '9001' ? first.future : Future.value();
          },
          onWatched: (channel) => watched.add(channel.id),
        )..start();
        t.zap(1);
        async.elapse(LiveTuner.zapDelay);
        first.completeError(const PlaybackAbandoned());
        async.flushMicrotasks();
        expect(t.error, isNull);
        expect(watched, ['9002']);
      });
    });
  });

  group('aperçu', () {
    test('5 appuis ↓ rapides : une seule ouverture, après l\'attente comptée '
        'du dernier, sans toucher au flux en cours avant', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        for (var i = 0; i < 5; i++) {
          t.zap(1);
          expect(t.previewing, isTrue);
          async.elapse(const Duration(milliseconds: 300));
        }
        expect(t.channel.id, '9006');
        // Pendant l'aperçu, le flux en cours n'est ni rouvert ni remplacé.
        async.elapse(
          LiveTuner.zapDelay -
              const Duration(milliseconds: 300) -
              const Duration(milliseconds: 1),
        );
        expect(opened, ['9001']);
        expect(t.opening, isFalse);
        async.elapse(const Duration(milliseconds: 1));
        expect(opened, ['9001', '9006']);
        expect(t.previewing, isFalse);
      });
    });

    test('retour sur la chaîne en cours : l\'aperçu finit, rien ne '
        's\'ouvre', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t
          ..zap(1)
          ..zap(1)
          ..zap(-1)
          ..zap(-1);
        expect(t.previewing, isFalse);
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001']);
      });
    });

    test('OK pendant l\'aperçu : la chaîne affichée s\'ouvre tout de '
        'suite, une seule fois', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        expect(t.confirm(), isFalse, reason: 'pas d\'aperçu');
        t
          ..zap(1)
          ..zap(1);
        expect(t.confirm(), isTrue);
        async.flushMicrotasks();
        expect(opened, ['9001', '9003']);
        expect(t.previewing, isFalse);
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001', '9003']);
      });
    });

    test('coupure pendant l\'aperçu, puis retour sur la chaîne coupée : '
        'elle se rouvre après l\'attente', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t
          ..zap(1)
          ..lost();
        // `opening` : une reconnexion programmée le met aussitôt, même si
        // son attente est aussi longue que celle de l'aperçu.
        expect(t.opening, isFalse);
        async.elapse(LiveTuner.zapDelay - const Duration(milliseconds: 1));
        expect(opened, [
          '9001',
        ], reason: 'aucune reconnexion pendant l\'aperçu');
        t.zap(-1);
        expect(t.previewing, isTrue);
        async.elapse(LiveTuner.zapDelay);
        expect(opened, ['9001', '9001']);
        expect(t.error, isNull);
      });
    });

    test('échec de la chaîne en cours pendant l\'aperçu : pas de message, '
        'la chaîne affichée s\'ouvre à la fin de l\'attente', () {
      fakeAsync((async) {
        final first = Completer<void>();
        final t = LiveTuner(
          channels: twelve,
          start: twelve[0],
          open: (channel, _) {
            opened.add(channel.id);
            return channel.id == '9001' ? first.future : Future.value();
          },
        )..start();
        t.zap(1);
        first.completeError(const PlaybackFailed());
        async.flushMicrotasks();
        expect(t.error, isNull, reason: 'message de 9001 sous le nom de 9002');
        expect(t.opening, isFalse);
        expect(t.previewing, isTrue);
        async.elapse(LiveTuner.zapDelay);
        expect(opened, ['9001', '9002']);
        expect(t.error, isNull);
      });
    });

    test('zapping depuis un message : le message part tout de suite, la '
        'chaîne affichée s\'ouvre après l\'attente', () {
      fakeAsync((async) {
        fail = (channel) =>
            channel.id == '9001' ? const PlaybackFailed() : null;
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        expect(t.error, isNotNull);
        t.zap(1);
        expect(t.error, isNull, reason: 'message de 9001 sous le nom de 9002');
        expect(t.previewing, isTrue);
        async.elapse(LiveTuner.zapDelay);
        expect(opened, ['9001', '9002']);
        expect(t.error, isNull);
      });
    });

    test('coupure pendant l\'aperçu : la chaîne affichée s\'ouvre à la fin '
        'de l\'attente, avec son droit à une reconnexion', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t.lost();
        async.elapse(LiveTuner.reconnectDelay);
        t
          ..zap(1)
          ..lost();
        async.elapse(LiveTuner.zapDelay);
        expect(opened, ['9001', '9001', '9002']);
        t.lost();
        async.elapse(LiveTuner.reconnectDelay);
        expect(opened, ['9001', '9001', '9002', '9002']);
        expect(t.error, isNull);
      });
    });
  });

  group('course au zapping (adresse lente à résoudre)', () {
    /// Comme l'écran : résout l'adresse (lente, [requests]), puis n'ouvre le
    /// flux que si l'ouverture est encore la bonne.
    LiveTuner slow(Map<String, Completer<void>> requests) => LiveTuner(
      channels: twelve,
      start: twelve[0],
      open: (channel, current) async {
        await requests[channel.id]!.future;
        if (!current()) throw const PlaybackAbandoned();
        opened.add(channel.id);
      },
      onWatched: (channel) => watched.add(channel.id),
    )..start();

    test('A lente, zapping sur B : B ouvert en dernier, A jamais', () {
      fakeAsync((async) {
        final requests = {'9001': Completer<void>(), '9002': Completer<void>()};
        final t = slow(requests);
        t.zap(1);
        async.elapse(LiveTuner.zapDelay);
        requests['9002']!.complete();
        async.flushMicrotasks();
        requests['9001']!.complete();
        async.flushMicrotasks();

        expect(opened, ['9002']);
        expect(watched, ['9002']);
        expect(t.channel.id, '9002');
        expect(t.opening, isFalse);
        expect(t.error, isNull);
      });
    });

    test('A lente, B encore en cours : A ne s\'ouvre pas, B finit', () {
      fakeAsync((async) {
        final requests = {'9001': Completer<void>(), '9002': Completer<void>()};
        final t = slow(requests);
        t.zap(1);
        async.elapse(LiveTuner.zapDelay);
        requests['9001']!.complete();
        async.flushMicrotasks();
        expect(opened, isEmpty);
        expect(t.opening, isTrue);
        requests['9002']!.complete();
        async.flushMicrotasks();

        expect(opened, ['9002']);
        expect(t.opening, isFalse);
      });
    });

    test('ouverture courante abandonnée (lecteur pris ailleurs) : pas de '
        'roue sans fin, message et « Réessayer »', () {
      fakeAsync((async) {
        fail = (_) => const PlaybackAbandoned();
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();

        expect(t.opening, isFalse);
        expect(t.error, const PlaybackFailed().message);
        fail = null;
        t.retry();
        async.flushMicrotasks();
        expect(t.error, isNull);
        expect(opened, ['9001', '9001']);
      });
    });
  });

  group('message d\'échec', () {
    String? shown(PlaybackFailed failure) {
      String? message;
      fakeAsync((async) {
        fail = (_) => failure;
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        message = t.error;
      });
      return message;
    }

    test('chaîne refusée : sans accuser un autre appareil', () {
      expect(
        shown(PlaybackFailed.fromMpv('cplayer: Failed to open segment')),
        'Le serveur refuse cette chaîne. Réessaie dans un moment.',
      );
    });

    /// Réponses à la lecture de l'abonnement, à donner à la main.
    late List<Completer<bool>> reads;
    LiveTuner reading(List<Channel> channels) {
      reads = [];
      return LiveTuner(
        channels: channels,
        start: channels[0],
        open: (channel, _) async {
          if (fail?.call(channel) case final Object error) throw error;
        },
        connectionsFull: () => (reads..add(Completer())).last.future,
      )..start();
    }

    const refused = 'Le serveur refuse cette chaîne. Réessaie dans un moment.';

    test('compte à sa limite : le message d\'abord, la phrase en plus quand '
        'la lecture répond', () {
      fakeAsync((async) {
        fail = (_) => const PlaybackFailed();
        final t = reading(twelve);
        async.flushMicrotasks();
        expect(t.error, refused);
        expect(reads, hasLength(1));

        reads.single.complete(true);
        async.flushMicrotasks();
        expect(t.error, '$refused ${PlaybackFailed.inUse}');
        async.elapse(const Duration(minutes: 5));
        expect(reads, hasLength(1), reason: 'aucune relance seule');

        t.retry();
        async.flushMicrotasks();
        expect(reads, hasLength(2), reason: 'une lecture par refus');
      });
    });

    test('compte sous sa limite : le message seul', () {
      fakeAsync((async) {
        fail = (_) => const PlaybackFailed();
        final t = reading(twelve);
        async.flushMicrotasks();
        reads.single.complete(false);
        async.flushMicrotasks();
        expect(t.error, refused);
      });
    });

    test('réponse arrivée après un zapping : rien ne change', () {
      fakeAsync((async) {
        fail = (channel) =>
            channel.id == '9001' ? const PlaybackFailed() : null;
        final t = reading(twelve);
        async.flushMicrotasks();
        t.zap(1);
        reads.single.complete(true);
        async.flushMicrotasks();
        expect(t.error, isNull);
        async.elapse(LiveTuner.zapDelay);
        expect(t.error, isNull);
      });
    });

    test('réseau, format et décodeur : l\'abonnement n\'est pas lu', () {
      fakeAsync((async) {
        for (final failure in const [
          PlaybackFailed(network: true),
          PlaybackFailed(unreadable: true),
          PlaybackFailed(unreadable: true, decoderRefused: true),
        ]) {
          fail = (_) => failure;
          reading(twelve);
          async.flushMicrotasks();
          expect(reads, isEmpty);
        }
      });
    });

    test('réseau, format et décodeur : les mêmes messages qu\'un film', () {
      for (final failure in const [
        PlaybackFailed(network: true),
        PlaybackFailed(unreadable: true),
        PlaybackFailed(unreadable: true, decoderRefused: true),
      ]) {
        expect(shown(failure), failure.message);
      }
    });
  });

  group('reconnexion', () {
    test('coupure : une nouvelle ouverture de la même chaîne après 1 s', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[2]);
        async.flushMicrotasks();
        t.lost();
        expect(t.opening, isTrue);
        async.elapse(const Duration(milliseconds: 999));
        expect(opened, ['9003']);
        async.elapse(const Duration(milliseconds: 1));
        expect(opened, ['9003', '9003']);
        expect(t.opening, isFalse);
        expect(t.error, isNull);
      });
    });

    test('2e coupure : message clair, plus aucun essai', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[2]);
        async.flushMicrotasks();
        t.lost();
        async.elapse(const Duration(seconds: 1));
        // Le flux repris tient longtemps : le droit à une reconnexion ne
        // revient pas pour autant (sinon une coupure toutes les 15 s boucle).
        async.elapse(const Duration(minutes: 10));
        t.lost();
        async.elapse(const Duration(minutes: 1));
        expect(opened, ['9003', '9003']);
        expect(t.opening, isFalse);
        expect(t.error, LiveTuner.lostMessage);
      });
    });

    test('refus du serveur : son message, aucun nouvel essai', () {
      fakeAsync((async) {
        fail = (_) => const PlaybackFailed();
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        async.elapse(const Duration(minutes: 1));
        expect(opened, ['9001']);
        expect(t.error, LiveTuner.refusedMessage);
        expect(watched, isEmpty);
        // Une fin de flux signalée après l'échec ne relance rien.
        t.lost();
        async.elapse(const Duration(minutes: 1));
        expect(opened, ['9001']);
      });
    });

    test('refus à la reconnexion : son message, aucun autre essai', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        fail = (_) => const PlaybackFailed();
        t.lost();
        async.elapse(const Duration(minutes: 1));
        expect(opened, ['9001', '9001']);
        expect(t.error, LiveTuner.refusedMessage);
      });
    });

    test('zapping pendant l\'attente : l\'attente est annulée', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t
          ..lost()
          ..zap(1);
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001', '9002']);
        expect(t.opening, isFalse);
      });
    });

    test(
      'zapping : la chaîne suivante a de nouveau droit à une reconnexion',
      () {
        fakeAsync((async) {
          final t = tuner(twelve, twelve[0]);
          async.flushMicrotasks();
          t.lost();
          async.elapse(const Duration(seconds: 1));
          t.zap(1);
          async.elapse(LiveTuner.zapDelay);
          t.lost();
          async.elapse(const Duration(seconds: 1));
          expect(opened, ['9001', '9001', '9002', '9002']);
          expect(t.error, isNull);
        });
      },
    );

    test(
      '« Réessayer » rouvre la chaîne et rend le droit à une reconnexion',
      () {
        fakeAsync((async) {
          final t = tuner(twelve, twelve[0]);
          async.flushMicrotasks();
          t.lost();
          async.elapse(const Duration(seconds: 1));
          t.lost();
          expect(t.error, LiveTuner.lostMessage);
          t.retry();
          async.flushMicrotasks();
          expect(t.error, isNull);
          t.lost();
          async.elapse(const Duration(seconds: 1));
          expect(opened, ['9001', '9001', '9001', '9001']);
          expect(t.error, isNull);
        });
      },
    );

    test('fin de flux pendant une ouverture ou une attente : ignorée', () {
      fakeAsync((async) {
        final pending = Completer<void>();
        final t = LiveTuner(
          channels: twelve,
          start: twelve[0],
          open: (channel, _) {
            opened.add(channel.id);
            return pending.future;
          },
        )..start();
        t.lost();
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001']);
        pending.complete();
        async.flushMicrotasks();
        t.zap(1);
        // L'ancien flux finit pendant l'attente du zapping.
        t.lost();
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001', '9002']);
      });
    });

    test('arrêté (app en arrière-plan) : ni zapping ni reconnexion en '
        'attente ne rouvrent', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t
          ..lost()
          ..zap(1)
          ..stop();
        async.elapse(const Duration(seconds: 5));
        t.retry();
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001']);
        t.dispose();
      });
    });

    test('fermé : plus rien ne s\'ouvre', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        async.flushMicrotasks();
        t
          ..lost()
          ..dispose();
        async.elapse(const Duration(seconds: 5));
        expect(opened, ['9001']);
      });
    });
  });

  group('bandeau et barres', () {
    test('bandeau : à l\'ouverture et à chaque zapping, puis masqué', () {
      fakeAsync((async) {
        final t = tuner(twelve, twelve[0]);
        expect(t.banner.visible, isTrue);
        async.elapse(LiveTuner.bannerFor);
        expect(t.banner.visible, isFalse);
        t.zap(1);
        expect(t.banner.visible, isTrue);
        async.elapse(LiveTuner.bannerFor - const Duration(seconds: 1));
        t.zap(1);
        async.elapse(LiveTuner.bannerFor - const Duration(seconds: 1));
        expect(t.banner.visible, isTrue, reason: 'relancé par le 2e appui');
        async.elapse(const Duration(seconds: 1));
        expect(t.banner.visible, isFalse);
      });
    });

    test('barres : masquées après le délai, sauf sous la souris', () {
      fakeAsync((async) {
        final bars = AutoHide(const Duration(seconds: 3))..show();
        async.elapse(const Duration(seconds: 3));
        expect(bars.visible, isFalse);
        bars
          ..show()
          ..hold = true;
        async.elapse(const Duration(seconds: 10));
        expect(bars.visible, isTrue);
        bars.hold = false;
        async.elapse(const Duration(seconds: 3));
        expect(bars.visible, isFalse);
        bars
          ..show()
          ..hide();
        expect(bars.visible, isFalse);
      });
    });
  });
}
