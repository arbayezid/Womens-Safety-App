import 'package:flutter/material.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:google_fonts/google_fonts.dart';
import 'package:shared_preferences/shared_preferences.dart';
import 'package:smart_safety/models/contact_model.dart';
import 'package:smart_safety/models/follow_up_settings.dart';
import 'package:smart_safety/screens/follow_up_sms_screen.dart';
import 'package:smart_safety/services/contact_service.dart';
import 'package:smart_safety/services/emergency_service.dart';
import 'package:smart_safety/services/follow_up_settings_service.dart';
import 'package:smart_safety/services/pin_security_service.dart';
import 'package:smart_safety/widgets/pin_input_dialog.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();
  GoogleFonts.config.allowRuntimeFetching = false;

  ContactModel contact(String id, String name) => ContactModel(
        id: id,
        name: name,
        phone: '0171100000$id',
        email: '$id@example.com',
        relationship: 'Family',
        contactUid: 'uid$id',
        isSyncedAppUser: true,
        syncStatus: 'synced',
      );

  Future<void> open(WidgetTester tester, {List<ContactModel>? contacts}) async {
    tester.view.physicalSize = const Size(1200, 4200);
    tester.view.devicePixelRatio = 2;
    addTearDown(tester.view.reset);
    ContactService.instance.resetMemoryCache();
    ContactService.instance
        .syncFromCloud(contacts ?? [contact('1', 'Mom'), contact('2', 'Dad'), contact('3', 'Sis')]);
    await tester.pumpWidget(const MaterialApp(home: FollowUpSmsScreen()));
    await tester.pumpAndSettle();
  }

  Future<FollowUpSettings> stored() => FollowUpSettingsService.load();

  Switch switchAt(WidgetTester tester, int index) =>
      tester.widget<Switch>(find.byType(Switch).at(index));

  setUp(() => SharedPreferences.setMockInitialValues({}));
  tearDown(() => EmergencyService.instance.activeAlertIdNotifier.value = null);

  testWidgets('shows the SMS estimate and updates it live', (tester) async {
    await open(tester);
    expect(
      find.text('2 contacts × 10 updates = up to 20 SMS per SOS (charged to your SIM balance)'),
      findsOneWidget,
    );

    await tester.tap(find.widgetWithText(ChoiceChip, '5').first);
    await tester.pumpAndSettle();
    expect(find.textContaining('2 contacts × 5 updates = up to 10 SMS'), findsOneWidget);
    expect((await stored()).maxFollowUps, 5);
  });

  testWidgets('warns when the settings could exceed the SMS budget, without blocking', (tester) async {
    await open(tester);
    await tester.tap(find.widgetWithText(ChoiceChip, '20'));
    await tester.tap(find.widgetWithText(ChoiceChip, 'All contacts'));
    await tester.pumpAndSettle();
    expect(find.textContaining('sends at most 25 in 30 minutes'), findsOneWidget);
    expect((await stored()).maxFollowUps, 20);
  });

  testWidgets('turning it off asks first', (tester) async {
    await open(tester);
    const question = 'Your contacts will not receive your updated location if you are moving. '
        'Turn off follow-up SMS?';

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    expect(find.text(question), findsOneWidget);
    await tester.tap(find.text('Keep on'));
    await tester.pumpAndSettle();
    expect(switchAt(tester, 0).value, isTrue);
    expect((await stored()).enabled, isTrue);

    await tester.tap(find.byType(Switch).first);
    await tester.pumpAndSettle();
    await tester.tap(find.text('Turn off'));
    await tester.pumpAndSettle();
    expect(switchAt(tester, 0).value, isFalse);
    expect((await stored()).enabled, isFalse);
  });

  testWidgets('read-only while SOS is active', (tester) async {
    await open(tester);
    const banner = 'Settings are locked while SOS is active.';
    expect(find.text(banner), findsNothing);

    EmergencyService.instance.activeAlertIdNotifier.value = 'alert1';
    await tester.pumpAndSettle();
    expect(find.text(banner), findsOneWidget);
    expect(switchAt(tester, 0).onChanged, isNull);
    for (final chip in tester.widgetList<ChoiceChip>(find.byType(ChoiceChip))) {
      expect(chip.onSelected, isNull);
    }
    for (final chip in tester.widgetList<FilterChip>(find.byType(FilterChip))) {
      expect(chip.onSelected, isNull);
    }

    EmergencyService.instance.activeAlertIdNotifier.value = null;
    await tester.pumpAndSettle();
    expect(find.text(banner), findsNothing);
    expect(switchAt(tester, 0).onChanged, isNotNull);
  });

  testWidgets('with a PIN: viewing is open, changing asks for it', (tester) async {
    await PinSecurityService.instance.setRealPin('1234');
    await open(tester);
    expect(find.text('Follow-up SMS'), findsOneWidget);
    expect(find.byType(PinInputDialog), findsNothing);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Always'));
    await tester.pumpAndSettle();
    expect(find.byType(PinInputDialog), findsOneWidget);
    await tester.tap(find.byIcon(Icons.close_rounded));
    await tester.pumpAndSettle();
    expect((await stored()).sendCondition, FollowUpSendCondition.offlineOnly);

    await tester.tap(find.widgetWithText(ChoiceChip, 'Always'));
    await tester.pumpAndSettle();
    for (final digit in ['1', '2', '3', '4']) {
      await tester.tap(find.descendant(of: find.byType(PinInputDialog), matching: find.text(digit)));
      await tester.pump();
    }
    await tester.pumpAndSettle();
    expect((await stored()).sendCondition, FollowUpSendCondition.always);

    // Asked once per visit.
    await tester.tap(find.widgetWithText(ChoiceChip, '500 m'));
    await tester.pumpAndSettle();
    expect(find.byType(PinInputDialog), findsNothing);
    expect((await stored()).minDistanceMeters, 500);
  });

  testWidgets('the last selected contact cannot be removed', (tester) async {
    await open(tester, contacts: [contact('1', 'Mom'), contact('2', 'Dad')]);
    await tester.tap(find.widgetWithText(FilterChip, 'Mom'));
    await tester.pumpAndSettle();
    expect((await stored()).selectedContactIds, ['2']);

    await tester.tap(find.widgetWithText(FilterChip, 'Dad'));
    await tester.pump();
    expect(find.text('At least one contact is needed.'), findsOneWidget);
    expect((await stored()).selectedContactIds, ['2']);
    await tester.pumpAndSettle(const Duration(seconds: 3));
  });
}
