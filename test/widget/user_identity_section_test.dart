import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:flutter_riverpod/flutter_riverpod.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:stepbattle/models/subscription_model.dart';
import 'package:stepbattle/models/user_model.dart';
import 'package:stepbattle/providers/local_profile_photo_provider.dart';
import 'package:stepbattle/providers/subscription_provider.dart';
import 'package:stepbattle/screens/profile/widgets/user_identity_section.dart';

UserModel _user({String name = 'Bunny', String code = '#PCX74'}) => UserModel(
      userId: 'u1',
      userCode: code,
      displayName: name,
      email: 'u1@test.com',
      createdAt: DateTime(2026, 1, 1),
      lastActiveAt: DateTime(2026, 12, 18),
    );

Widget _host(UserModel user, {double width = 390}) => ProviderScope(
      overrides: [
        subscriptionProvider.overrideWithValue(SubscriptionState.basic),
        localProfilePhotoProvider
            .overrideWith((ref) => LocalProfilePhotoNotifier(uid: null, ref: ref)),
        pendingProfilePhotoUploadProvider.overrideWith((ref) async => false),
      ],
      child: MaterialApp(
        home: Scaffold(
          body: Center(
            child: SizedBox(
              width: width,
              child: Padding(
                padding: const EdgeInsets.symmetric(horizontal: 24),
                child: UserIdentitySection(user: user),
              ),
            ),
          ),
        ),
      ),
    );

void main() {
  testWidgets('shows the user code under the name and copies it on tap',
      (tester) async {
    String? copied;
    tester.binding.defaultBinaryMessenger.setMockMethodCallHandler(
      SystemChannels.platform,
      (call) async {
        if (call.method == 'Clipboard.setData') {
          copied = (call.arguments as Map)['text'] as String;
        }
        return null;
      },
    );

    await tester.pumpWidget(_host(_user()));
    await tester.pump();

    expect(find.text('Bunny'), findsOneWidget);
    expect(find.text('#PCX74'), findsOneWidget);
    // Code sits below the name.
    expect(tester.getTopLeft(find.text('#PCX74')).dy,
        greaterThan(tester.getBottomLeft(find.text('Bunny')).dy - 1));

    await tester.tap(find.text('#PCX74'));
    await tester.pump();
    expect(copied, '#PCX74');
    expect(find.text('Copied #PCX74'), findsOneWidget);
  });

  testWidgets('edit button sits in the name row', (tester) async {
    await tester.pumpWidget(_host(_user()));
    await tester.pump();

    final edit = find.byTooltip('Edit profile');
    expect(edit, findsOneWidget);
    final nameCentre = tester.getCenter(find.text('Bunny')).dy;
    expect((tester.getCenter(edit).dy - nameCentre).abs(), lessThan(10));
  });

  testWidgets('a long name ellipsizes but never pushes the edit button off',
      (tester) async {
    await tester.pumpWidget(_host(
        _user(name: 'Venkata Vikram Challagolla Extraordinarily Long'),
        width: 320));
    await tester.pump();

    expect(tester.takeException(), isNull);
    final edit = find.byTooltip('Edit profile');
    expect(edit, findsOneWidget);
    final box = find.byType(UserIdentitySection);
    expect(tester.getTopRight(edit).dx,
        lessThanOrEqualTo(tester.getTopRight(box).dx));
  });

  testWidgets('no code line when the user has no code yet', (tester) async {
    await tester.pumpWidget(_host(_user(code: '')));
    await tester.pump();
    expect(find.byIcon(Icons.copy_rounded), findsNothing);
  });
}
