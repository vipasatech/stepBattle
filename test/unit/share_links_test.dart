import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/config/share_links.dart';
import 'package:stepbattle/models/user_model.dart';

/// Covers the one thing that would have shipped this feature broken: a
/// user_code is stored WITH its leading '#', and '#' is the URL fragment
/// delimiter. The wire format must drop it and the parser must put it back.
void main() {
  group('profileUrl', () {
    test('drops the stored # so the code survives as a path segment', () {
      final url = ShareLinks.profileUrl('#C6CSQ');
      expect(url, 'https://stepbattle.fit/u/C6CSQ');
      // The whole point: no fragment, so the code reaches the server and
      // Universal-Link path matching can see it.
      expect(Uri.parse(url!).fragment, isEmpty);
      expect(Uri.parse(url).pathSegments, ['u', 'C6CSQ']);
    });

    test('accepts a code given without the #', () {
      expect(ShareLinks.profileUrl('C6CSQ'), 'https://stepbattle.fit/u/C6CSQ');
    });

    test('uppercases and trims', () {
      expect(ShareLinks.profileUrl('  #c6csq '),
          'https://stepbattle.fit/u/C6CSQ');
    });

    test('returns null rather than a link to nowhere', () {
      for (final bad in ['', '#', '   ', 'C6CS', 'C6CSQQ', 'C6CS!', '#C0CSQ']) {
        expect(ShareLinks.profileUrl(bad), isNull, reason: 'input: "$bad"');
      }
    });

    test('rejects the look-alike characters the alphabet excludes', () {
      // generateUserCode deliberately omits 0/O and 1/I.
      for (final bad in ['C0CSQ', 'C1CSQ', 'COCSQ', 'CICSQ']) {
        final hasExcluded = bad
            .split('')
            .any((c) => !ShareLinks.codeAlphabet.contains(c));
        if (hasExcluded) {
          expect(ShareLinks.profileUrl(bad), isNull, reason: 'input: "$bad"');
        }
      }
    });
  });

  group('profileCodeFromUri', () {
    test('round-trips what profileUrl produced', () {
      const stored = '#C6CSQ';
      final url = ShareLinks.profileUrl(stored)!;
      expect(ShareLinks.profileCodeFromUri(Uri.parse(url)), stored);
    });

    test('returns the stored form, # included, ready for searchByUserCode',
        () {
      final code = ShareLinks.profileCodeFromUri(
          Uri.parse('https://stepbattle.fit/u/C6CSQ'));
      expect(code, '#C6CSQ');
      expect(code!.startsWith('#'), isTrue,
          reason: 'FriendService.search branches on startsWith("#")');
    });

    test('tolerates www, lowercase and a trailing slash', () {
      for (final u in [
        'https://www.stepbattle.fit/u/c6csq',
        'https://stepbattle.fit/u/C6CSQ/',
        'HTTPS://StepBattle.fit/u/C6CSQ',
        'http://stepbattle.fit/u/C6CSQ',
      ]) {
        expect(ShareLinks.profileCodeFromUri(Uri.parse(u)), '#C6CSQ',
            reason: 'input: $u');
      }
    });

    test('handles the custom scheme, where the host IS the first segment',
        () {
      // Uri.parse('stepbattle://u/C6CSQ') -> host 'u', path '/C6CSQ'.
      final uri = Uri.parse('stepbattle://u/C6CSQ');
      expect(uri.host, 'u', reason: 'guards the assumption this test rests on');
      expect(uri.pathSegments.where((s) => s.isNotEmpty).length, 1);
      expect(ShareLinks.profileCodeFromUri(uri), '#C6CSQ');
    });

    test('handles a percent-encoded #', () {
      expect(
          ShareLinks.profileCodeFromUri(
              Uri.parse('https://stepbattle.fit/u/%23C6CSQ')),
          '#C6CSQ');
    });

    test('ignores query strings and fragments', () {
      expect(
          ShareLinks.profileCodeFromUri(
              Uri.parse('https://stepbattle.fit/u/C6CSQ?utm_source=wa#top')),
          '#C6CSQ');
    });

    group('must NOT match', () {
      test('other paths on our own host', () {
        for (final u in [
          'https://stepbattle.fit/pricing',
          'https://stepbattle.fit/u',
          'https://stepbattle.fit/u/C6CSQ/extra',
          'https://stepbattle.fit/users/C6CSQ',
          'https://stepbattle.fit/',
        ]) {
          expect(ShareLinks.profileCodeFromUri(Uri.parse(u)), isNull,
              reason: 'input: $u');
        }
      });

      test('the auth callbacks — mistaking one would break sign-in', () {
        for (final u in [
          'io.supabase.stepbattle://login-callback/',
          'com.googleusercontent.apps.83248241496-abc://oauth',
          'stepbattle://upgrade?plan=pro',
        ]) {
          expect(ShareLinks.profileCodeFromUri(Uri.parse(u)), isNull,
              reason: 'input: $u');
        }
      });

      test('look-alike hosts', () {
        for (final u in [
          'https://stepbattle.fit.evil.com/u/C6CSQ',
          'https://notstepbattle.fit/u/C6CSQ',
          'https://stepbattle.app/u/C6CSQ',
        ]) {
          expect(ShareLinks.profileCodeFromUri(Uri.parse(u)), isNull,
              reason: 'input: $u');
        }
      });

      test('a malformed code in an otherwise valid link', () {
        for (final u in [
          'https://stepbattle.fit/u/TOOLONGCODE',
          'https://stepbattle.fit/u/AB',
          'https://stepbattle.fit/u/C0CSQ',
        ]) {
          expect(ShareLinks.profileCodeFromUri(Uri.parse(u)), isNull,
              reason: 'input: $u');
        }
      });
    });
  });

  group('profileRouteFromUri', () {
    test('returns a route with NO # — it would become a fragment', () {
      final route = ShareLinks.profileRouteFromUri(
          Uri.parse('https://stepbattle.fit/u/C6CSQ'));
      expect(route, '/u/C6CSQ');
      expect(route, isNot(contains('#')));
      // Prove the failure mode this guards: with the '#' left in, the
      // route string parses as a different path entirely.
      expect(Uri.parse('/u/#C6CSQ').path, '/u/');
      expect(Uri.parse(route!).path, '/u/C6CSQ');
    });

    test('is null for anything that is not a profile link', () {
      for (final u in [
        'https://stepbattle.fit/pricing',
        'io.supabase.stepbattle://login-callback/',
        'stepbattle://upgrade?plan=pro',
      ]) {
        expect(ShareLinks.profileRouteFromUri(Uri.parse(u)), isNull,
            reason: 'input: $u');
      }
    });
  });

  group('profileShareText', () {
    test('carries both the human code and the link', () {
      final text = ShareLinks.profileShareText('#C6CSQ')!;
      expect(text, contains('#C6CSQ'),
          reason: 'apps that do not linkify still leave a typeable code');
      expect(text, contains('https://stepbattle.fit/u/C6CSQ'));
    });

    test('uses the display name when there is one', () {
      expect(ShareLinks.profileShareText('#C6CSQ', displayName: 'Sanvith'),
          startsWith('Add Sanvith on StepBattle'));
      expect(ShareLinks.profileShareText('#C6CSQ', displayName: '   '),
          startsWith('Add me on StepBattle'));
      expect(ShareLinks.profileShareText('#C6CSQ'),
          startsWith('Add me on StepBattle'));
    });

    test('is null for an invalid code', () {
      expect(ShareLinks.profileShareText(''), isNull);
    });
  });

  group('contract with UserModel.generateUserCode', () {
    test('every generated code produces a valid, round-tripping link', () {
      for (var i = 0; i < 200; i++) {
        final generated = UserModel.generateUserCode();
        expect(generated.startsWith('#'), isTrue,
            reason: 'if this ever changes, ShareLinks must change with it');
        expect(generated.length, ShareLinks.codeLength + 1);

        final url = ShareLinks.profileUrl(generated);
        expect(url, isNotNull, reason: 'generated: $generated');
        expect(ShareLinks.profileCodeFromUri(Uri.parse(url!)), generated);
      }
    });
  });
}
