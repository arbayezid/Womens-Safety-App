import 'package:flutter/material.dart';

import '../core/app_colors.dart';
import '../core/app_text.dart';
import '../core/app_tokens.dart';
import '../models/contact_model.dart';
import '../models/follow_up_settings.dart';
import '../models/location_fix.dart';
import '../services/auth_service.dart';
import '../services/contact_service.dart';
import '../services/emergency_service.dart';
import '../services/follow_up_settings_service.dart';
import '../services/pin_security_service.dart';
import '../services/sms_budget.dart';
import '../services/sms_settings.dart';
import '../services/sos_sms_formatter.dart';
import '../widgets/pin_input_dialog.dart';
import '../widgets/ui/app_snack.dart';
import '../widgets/ui/ui_tone.dart';

/// Settings > Follow-up location SMS: what is texted after the first SOS SMS while SOS is active.
/// Read-only during an SOS. Changing anything needs the security PIN when one is set.
class FollowUpSmsScreen extends StatefulWidget {
  const FollowUpSmsScreen({super.key});

  @override
  State<FollowUpSmsScreen> createState() => _FollowUpSmsScreenState();
}

class _FollowUpSmsScreenState extends State<FollowUpSmsScreen> {
  FollowUpSettings _settings = const FollowUpSettings();
  List<ContactModel> _contacts = const [];
  bool _smsAlertsOn = true;
  bool _loading = true;

  /// The PIN is asked once per visit.
  bool _pinVerified = false;

  @override
  void initState() {
    super.initState();
    _load();
  }

  Future<void> _load() async {
    final settings = await FollowUpSettingsService.load();
    final contacts =
        FollowUpSettingsService.textableContacts(await ContactService.instance.getContacts());
    final smsAlertsOn = await SmsSettings.isEnabled();
    if (!mounted) return;
    setState(() {
      _settings = settings;
      _contacts = contacts;
      _smsAlertsOn = smsAlertsOn;
      _loading = false;
    });
  }

  bool get _isLocked =>
      EmergencyService.instance.activeAlertId != null ||
      EmergencyService.instance.sosInProgressNotifier.value;

  List<ContactModel> get _recipients => _settings.recipientsFrom(_contacts);

  // ── Changes ────────────────────────────────────────────────────────────────

  Future<void> _change(FollowUpSettings Function(FollowUpSettings current) update) async {
    if (_isLocked || !await _unlock() || !mounted) return;
    if (_settings.enabled && !update(_settings).enabled && !await _confirmTurnOff()) return;
    // An SOS may have started while a dialog was open.
    if (!mounted || _isLocked) return;
    final next = update(_settings);
    setState(() => _settings = next);
    await FollowUpSettingsService.save(next);
  }

  Future<bool> _unlock() async {
    if (_pinVerified) return true;
    if (!await PinSecurityService.instance.isRealPinConfigured()) return true;
    if (!mounted) return false;
    // The Duress PIN is handled by the dialog itself and returns false here.
    final verified = await PinInputDialog.show(
      context,
      mode: PinDialogMode.verify,
      customSubtitle: 'Enter your 4-digit PIN to change follow-up SMS settings',
    );
    return _pinVerified = verified == true;
  }

  Future<bool> _confirmTurnOff() async {
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (ctx) => AlertDialog(
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(AppRadius.xl)),
        title: Text('Turn off follow-up SMS', style: AppText.sectionTitle),
        content: Text(
          'Your contacts will not receive your updated location if you are moving. '
          'Turn off follow-up SMS?',
          style: AppText.body,
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(false),
            child: Text('Keep on', style: AppText.label.copyWith(color: AppColors.primary)),
          ),
          TextButton(
            onPressed: () => Navigator.of(ctx).pop(true),
            child: Text('Turn off', style: AppText.label.copyWith(color: AppColors.sosRed)),
          ),
        ],
      ),
    );
    return confirmed == true;
  }

  void _toggleContact(ContactModel contact) {
    final ids = _recipients.map((c) => c.id).toList();
    if (!ids.remove(contact.id)) {
      ids.add(contact.id);
    } else if (ids.isEmpty) {
      AppSnack.show(context, 'At least one contact is needed.', tone: UiTone.warning);
      return;
    }
    _change((s) => s.copyWith(selectedContactIds: ids));
  }

  // ── Screen ─────────────────────────────────────────────────────────────────

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: AppColors.background,
      appBar: AppBar(
        backgroundColor: AppColors.background,
        elevation: 0,
        foregroundColor: AppColors.textPrimary,
        title: Text('Follow-up Location SMS',
            style: AppText.greeting.copyWith(color: AppColors.textPrimary)),
      ),
      body: _loading
          ? const Center(child: CircularProgressIndicator())
          : ListenableBuilder(
              listenable: Listenable.merge([
                EmergencyService.instance.activeAlertIdNotifier,
                EmergencyService.instance.sosInProgressNotifier,
              ]),
              builder: (context, _) => _buildContent(locked: _isLocked),
            ),
    );
  }

  Widget _buildContent({required bool locked}) {
    final s = _settings;
    final canEdit = !locked;
    final canEditOptions = canEdit && s.enabled;

    return ListView(
      padding: const EdgeInsets.fromLTRB(20, 8, 20, 28),
      children: [
        if (locked) ...[
          _banner('Settings are locked while SOS is active.', Icons.lock_outline_rounded),
          const SizedBox(height: 12),
        ],
        if (!_smsAlertsOn) ...[
          _banner('SMS alerts are off in Settings, so no follow-up SMS will be sent.',
              Icons.sms_failed_outlined),
          const SizedBox(height: 12),
        ],
        Text(
          'While SOS is active, your contacts get more text messages with your new location. '
          'The first SOS SMS always goes to every contact with a phone number, '
          'whatever you choose here.',
          style: AppText.body.copyWith(color: AppColors.textSecondary),
        ),
        const SizedBox(height: 16),
        _card([
          _switchRow(
            label: 'Follow-up SMS',
            help: 'Text your new location while SOS is active.',
            value: s.enabled,
            onChanged: canEdit ? (v) => _change((s) => s.copyWith(enabled: v)) : null,
          ),
        ]),
        const SizedBox(height: 16),
        _card([
          _choiceRow<FollowUpSendCondition>(
            label: 'When to send',
            help: s.sendCondition == FollowUpSendCondition.offlineOnly
                ? 'Only while your live location cannot reach the app (no internet). Saves SMS.'
                : 'Also while your live location is shared over the internet.',
            options: const {
              FollowUpSendCondition.offlineOnly: 'Without internet',
              FollowUpSendCondition.always: 'Always',
            },
            selected: s.sendCondition,
            onSelected: canEditOptions ? (v) => _change((s) => s.copyWith(sendCondition: v)) : null,
          ),
          _choiceRow<int?>(
            label: 'Time between updates',
            help: s.intervalMode == FollowUpIntervalMode.auto
                ? 'Automatic: every 2 minutes in a fast vehicle, 3 in a slow one, 5 on foot.'
                : 'At least ${s.fixedIntervalMinutes} minutes between two updates.',
            options: {
              null: 'Automatic',
              for (final m in FollowUpSettings.intervalOptions) m: '$m min',
            },
            selected: s.intervalMode == FollowUpIntervalMode.auto ? null : s.fixedIntervalMinutes,
            onSelected: canEditOptions
                ? (v) => _change((s) => v == null
                    ? s.copyWith(intervalMode: FollowUpIntervalMode.auto)
                    : s.copyWith(intervalMode: FollowUpIntervalMode.fixed, fixedIntervalMinutes: v))
                : null,
          ),
          _choiceRow<int>(
            label: 'Distance moved',
            help: 'An update is sent only after you have moved at least this far.',
            options: {for (final m in FollowUpSettings.minDistanceOptions) m: '$m m'},
            selected: s.minDistanceMeters,
            onSelected: canEditOptions ? (v) => _change((s) => s.copyWith(minDistanceMeters: v)) : null,
          ),
          _switchRow(
            label: 'Check-in when not moving',
            help: 'One SMS every 15 minutes while you stay in the same place.',
            value: s.stationaryCheckIn,
            onChanged:
                canEditOptions ? (v) => _change((s) => s.copyWith(stationaryCheckIn: v)) : null,
          ),
          _choiceRow<int>(
            label: 'Maximum updates',
            help: 'Follow-up SMS stop after this many updates in one SOS.',
            options: {for (final m in FollowUpSettings.maxFollowUpsOptions) m: '$m'},
            selected: s.maxFollowUps,
            onSelected: canEditOptions ? (v) => _change((s) => s.copyWith(maxFollowUps: v)) : null,
          ),
        ]),
        const SizedBox(height: 16),
        _card([
          _choiceRow<FollowUpRecipients>(
            label: 'Who gets updates',
            help: 'Fewer contacts means fewer SMS from your balance.',
            options: const {
              FollowUpRecipients.selectedContacts: 'Selected contacts',
              FollowUpRecipients.allContacts: 'All contacts',
            },
            selected: s.recipients,
            onSelected: canEditOptions ? (v) => _change((s) => s.copyWith(recipients: v)) : null,
          ),
          if (_contacts.isEmpty)
            _padded(Text(
              'No contact can be texted yet. Add a phone number to a contact who accepted your '
              'request.',
              style: AppText.body.copyWith(color: AppColors.textSecondary),
            ))
          else if (s.recipients == FollowUpRecipients.selectedContacts)
            _contactsRow(canEditOptions),
        ]),
        const SizedBox(height: 16),
        ..._estimate(),
      ],
    );
  }

  Widget _contactsRow(bool enabled) {
    final selected = _recipients.map((c) => c.id).toSet();
    return _padded(Wrap(
      spacing: 8,
      runSpacing: 4,
      children: [
        for (final c in _contacts)
          FilterChip(
            label: Text(c.name.trim().isEmpty ? c.phone : c.name),
            labelStyle: AppText.label.copyWith(
                color: selected.contains(c.id) ? AppColors.primary : AppColors.textPrimary),
            selected: selected.contains(c.id),
            selectedColor: AppColors.primarySurface,
            backgroundColor: AppColors.neutralTile,
            checkmarkColor: AppColors.primary,
            side: BorderSide.none,
            onSelected: enabled ? (_) => _toggleContact(c) : null,
          ),
      ],
    ));
  }

  List<Widget> _estimate() {
    final s = _settings;
    if (!s.enabled || _contacts.isEmpty) return const [];
    final people = _recipients.length;
    final total = people * s.maxFollowUps;
    final worst = worstCaseSmsPerWindow(
      settings: s,
      followUpRecipients: people,
      firstSmsCount: _contacts.length * _firstSmsSegments(),
    );
    return [
      Text(
        '$people ${people == 1 ? 'contact' : 'contacts'} × ${s.maxFollowUps} updates = '
        'up to $total SMS per SOS (charged to your SIM balance)',
        style: AppText.cardTitle.copyWith(color: AppColors.textPrimary),
      ),
      if (worst > SmsBudget.limit) ...[
        const SizedBox(height: 12),
        _banner(
          'These settings could need up to $worst SMS in 30 minutes, including the first SOS SMS. '
          'Android may block an app that sends too many, so Woman Guard sends at most '
          '${SmsBudget.limit} in 30 minutes. Further updates wait and are sent later.',
          Icons.warning_amber_rounded,
        ),
      ],
    ];
  }

  /// Segments of a typical first SOS SMS with this user's name.
  int _firstSmsSegments() {
    final now = DateTime.now();
    return smsSegments(EmergencyService.instance.buildSosSmsMessage(
      userName: AuthService.instance.displayName,
      fix: LocationFix(
          latitude: 23.76140, longitude: 90.44534, accuracy: 12, timestamp: now, speedMps: 12, bearing: 45),
      time: now,
    ));
  }

  // ── Building blocks ────────────────────────────────────────────────────────

  Widget _card(List<Widget> rows) => Material(
        color: AppColors.surface,
        borderRadius: BorderRadius.circular(AppRadius.xl),
        child: Padding(
          padding: const EdgeInsets.symmetric(vertical: 6),
          child: Column(crossAxisAlignment: CrossAxisAlignment.stretch, children: rows),
        ),
      );

  Widget _padded(Widget child) =>
      Padding(padding: const EdgeInsets.symmetric(horizontal: 16, vertical: 8), child: child);

  Widget _labels(String label, String help) => Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(label, style: AppText.cardTitle.copyWith(color: AppColors.textPrimary)),
          const SizedBox(height: 2),
          Text(help, style: AppText.caption.copyWith(color: AppColors.textSecondary)),
        ],
      );

  Widget _switchRow({
    required String label,
    required String help,
    required bool value,
    required ValueChanged<bool>? onChanged,
  }) =>
      _padded(Row(
        children: [
          Expanded(child: _labels(label, help)),
          const SizedBox(width: 8),
          Switch(
            value: value,
            onChanged: onChanged,
            activeThumbColor: AppColors.primary,
            activeTrackColor: AppColors.primarySurface,
            inactiveThumbColor: AppColors.textSecondary,
            inactiveTrackColor: AppColors.neutralTile,
          ),
        ],
      ));

  Widget _choiceRow<T>({
    required String label,
    required String help,
    required Map<T, String> options,
    required T selected,
    required ValueChanged<T>? onSelected,
  }) =>
      _padded(Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          _labels(label, help),
          const SizedBox(height: 6),
          Wrap(
            spacing: 8,
            runSpacing: 4,
            children: [
              for (final entry in options.entries)
                ChoiceChip(
                  label: Text(entry.value),
                  labelStyle: AppText.label.copyWith(
                      color: entry.key == selected ? AppColors.primary : AppColors.textPrimary),
                  selected: entry.key == selected,
                  selectedColor: AppColors.primarySurface,
                  backgroundColor: AppColors.neutralTile,
                  showCheckmark: false,
                  side: BorderSide.none,
                  onSelected: onSelected == null
                      ? null
                      : (_) {
                          if (entry.key != selected) onSelected(entry.key);
                        },
                ),
            ],
          ),
        ],
      ));

  Widget _banner(String text, IconData icon) => Container(
        padding: const EdgeInsets.all(12),
        decoration: BoxDecoration(
          color: AppColors.warningBanner,
          borderRadius: BorderRadius.circular(AppRadius.md),
        ),
        child: Row(
          crossAxisAlignment: CrossAxisAlignment.start,
          children: [
            Icon(icon, size: 18, color: AppColors.warningBannerText),
            const SizedBox(width: 10),
            Expanded(
              child: Text(text, style: AppText.body.copyWith(color: AppColors.warningBannerText)),
            ),
          ],
        ),
      );
}
