import 'package:flutter/material.dart';
import 'package:firebase_auth/firebase_auth.dart';
import 'package:firebase_database/firebase_database.dart';

import 'alerts.dart';
import 'household.dart';
import 'activity.dart';
import 'ir_remote.dart';

// ===================================================================
// APPLIANCE TYPE OPTIONS
// Each has an icon shown in the type picker grid. Extend this list (and
// kApplianceBrands below) if you add new appliance categories later.
// ===================================================================
class ApplianceType {
  final String label;
  final IconData icon;

  const ApplianceType(this.label, this.icon);
}

const List<ApplianceType> kApplianceTypes = [
  ApplianceType("Aircon", Icons.ac_unit),
  ApplianceType("Fridge", Icons.kitchen),
  ApplianceType("TV", Icons.tv),
  ApplianceType("Light", Icons.lightbulb_outline),
  ApplianceType("Washer", Icons.local_laundry_service),
  ApplianceType("Fan", Icons.mode_fan_off),
  ApplianceType("Heater", Icons.thermostat),
  // Anything not listed. The user types what it is (saved as the type)
  // and its brand; the plug icon matches how Home, Appliances and Report
  // already show unknown types.
  ApplianceType(kOtherOption, Icons.power),
];

bool _isOtherType(ApplianceType? type) => type?.label == kOtherOption;

/// Value used in the Brand and Room dropdowns for "not in the list".
/// Picking it shows a text box so the user can type their own.
const String kOtherOption = "Other";

// ===================================================================
// BRANDS PER APPLIANCE TYPE
// The Brand dropdown only lists the brands for the selected type, so a
// user can't pair e.g. "Daikin" with a TV. Anything missing is covered
// by the "Other" option at the bottom of the dropdown.
// ===================================================================
const Map<String, List<String>> kApplianceBrands = {
  "Aircon": [
    "Carrier", "Koppel", "Condura", "Kolin", "LG", "Samsung", "Panasonic",
    "Daikin", "Midea", "TCL", "Hitachi", "Fujidenzo", "American Home",
  ],
  "Fridge": [
    "Samsung", "LG", "Panasonic", "Sharp", "Condura", "Whirlpool",
    "Fujidenzo", "Hisense", "Midea", "Haier", "Electrolux", "American Home",
  ],
  "TV": [
    "Samsung", "LG", "Sony", "TCL", "Hisense", "Sharp", "Panasonic",
    "Xiaomi", "Skyworth", "Devant", "Coocaa",
  ],
  "Light": [
    "Philips", "Firefly", "Omni", "Akari", "Osram", "GE", "Xiaomi",
    "TP-Link Tapo",
  ],
  "Washer": [
    "LG", "Samsung", "Panasonic", "Electrolux", "Whirlpool", "Sharp",
    "Fujidenzo", "Haier", "Hanabishi", "Midea", "American Home",
  ],
  "Fan": [
    "Asahi", "Hanabishi", "Standard", "Dowell", "Kolin", "Union",
    "Imarflex", "Xiaomi", "Panasonic", "Iwata", "Camel",
  ],
  "Heater": [
    "Ariston", "Panasonic", "Joven", "Rheem", "Centon", "Alpha",
    "Electrolux", "Imarflex",
  ],
};

// ===================================================================
// ROOMS
// Fixed list for the Room dropdown; "Other" lets the user type a room
// that isn't here.
// ===================================================================
const List<String> kRooms = [
  "Living Room",
  "Kitchen",
  "Dining Room",
  "Bedroom",
  "Master Bedroom",
  "Kids' Room",
  "Bathroom",
  "Laundry Area",
  "Home Office",
  "Garage",
  "Outdoor / Garden",
];

class AddAppliancePage extends StatefulWidget {
  // When set, this page edits that already-claimed device's info instead
  // of claiming a new one — the Device ID field becomes read-only.
  final String? editDeviceId;

  const AddAppliancePage({super.key, this.editDeviceId});

  @override
  State<AddAppliancePage> createState() => _AddAppliancePageState();
}

class _AddAppliancePageState extends State<AddAppliancePage> {
  final _formKey = GlobalKey<FormState>();

  final _deviceIdController = TextEditingController();
  final _nameController = TextEditingController();
  final _customBrandController = TextEditingController();
  final _customRoomController = TextEditingController();
  final _customTypeController = TextEditingController();
  final _maxWattsController = TextEditingController();
  final _maxDailyKwhController = TextEditingController();
  final _lifespanController = TextEditingController();

  /// The saved lifespan when editing a light, for the "used so far" bar.
  LightLifespan? _existingLifespan;

  /// Ticked "I replaced the bulb": the next save restarts the count.
  bool _bulbReplaced = false;

  ApplianceType? _selectedType;
  // Dropdown selections. Either can be kOtherOption, in which case the
  // real value is whatever was typed in the matching custom controller.
  String? _selectedBrand;
  String? _selectedRoom;
  bool _isSaving = false;
  bool _isRemoving = false;
  bool _isResettingWifi = false;
  bool _isLoadingExisting = false;

  bool get _isBusy => _isSaving || _isRemoving || _isResettingWifi;

  bool get _isEditing => widget.editDeviceId != null;

  @override
  void initState() {
    super.initState();
    if (_isEditing) {
      _deviceIdController.text = widget.editDeviceId!;
      _loadExistingInfo();
    }
  }

  Future<void> _loadExistingInfo() async {
    setState(() => _isLoadingExisting = true);
    try {
      final limitsSnapshot =
          await FirebaseDatabase.instance.ref('devices/${widget.editDeviceId}/limits').get();
      final limits = DeviceLimits.fromMap(limitsSnapshot.value);
      if (limits.maxWatts != null) {
        _maxWattsController.text = limits.maxWatts!.toStringAsFixed(0);
      }
      if (limits.maxDailyKwh != null) {
        _maxDailyKwhController.text = limits.maxDailyKwh!.toStringAsFixed(2);
      }

      final lifespanSnapshot =
          await FirebaseDatabase.instance.ref('devices/${widget.editDeviceId}/lifespan').get();
      _existingLifespan = LightLifespan.fromMap(lifespanSnapshot.value);
      if (_existingLifespan != null) {
        _lifespanController.text = _existingLifespan!.hours.toStringAsFixed(0);
      }

      final snapshot =
          await FirebaseDatabase.instance.ref('devices/${widget.editDeviceId}/info').get();
      final info = snapshot.value;
      if (info is Map) {
        _nameController.text = (info['name'] as String?) ?? '';
        final typeLabel = ((info['type'] as String?) ?? '').trim();
        _selectedType = kApplianceTypes.cast<ApplianceType?>().firstWhere(
              (t) => t?.label == typeLabel,
              orElse: () => null,
            );
        // A custom type (typed via "Other") reopens as Other with its
        // name filled in.
        if (_selectedType == null && typeLabel.isNotEmpty) {
          _selectedType = kApplianceTypes.firstWhere(_isOtherType);
          _customTypeController.text = typeLabel;
        }

        // A saved value that isn't in the list (typed via "Other", or
        // from before these were dropdowns) reopens as "Other" with the
        // text filled in, so nothing the user entered is lost.
        final brand = ((info['brand'] as String?) ?? '').trim();
        if (_isOtherType(_selectedType)) {
          // No brand list for "Other" — the brand is always typed in.
          _selectedBrand = kOtherOption;
          _customBrandController.text = brand;
        } else if (brand.isNotEmpty && _selectedType != null) {
          if (_brandsFor(_selectedType).contains(brand)) {
            _selectedBrand = brand;
          } else {
            _selectedBrand = kOtherOption;
            _customBrandController.text = brand;
          }
        }

        final room = ((info['room'] as String?) ?? '').trim();
        if (room.isNotEmpty) {
          if (kRooms.contains(room)) {
            _selectedRoom = room;
          } else {
            _selectedRoom = kOtherOption;
            _customRoomController.text = room;
          }
        }
      }
    } finally {
      if (mounted) setState(() => _isLoadingExisting = false);
    }
  }

  List<String> _brandsFor(ApplianceType? type) =>
      type == null ? const [] : (kApplianceBrands[type.label] ?? const []);

  /// Picking a type. A brand chosen for the previous type may not make
  /// the new one, so changing the type clears the brand and the user
  /// picks again.
  void _selectType(ApplianceType type) {
    setState(() {
      if (_selectedType != type) {
        // "Other" has no brand list, so its brand is always typed in.
        _selectedBrand = _isOtherType(type) ? kOtherOption : null;
        _customBrandController.clear();
        if (!_isOtherType(type)) _customTypeController.clear();
      }
      _selectedType = type;
      _applySuggestedLimits();
    });
  }

  /// What gets saved as the type: the typed name for "Other".
  String get _typeValue =>
      _isOtherType(_selectedType) ? _customTypeController.text.trim() : _selectedType!.label;

  String get _brandValue => _selectedBrand == kOtherOption
      ? _customBrandController.text.trim()
      : (_selectedBrand ?? '');

  String get _roomValue => _selectedRoom == kOtherOption
      ? _customRoomController.text.trim()
      : (_selectedRoom ?? '');

  // What the limit boxes were last auto-filled with. A box still holding
  // exactly this (or empty) hasn't been touched by the user, so it's
  // safe to replace when the type or brand changes; anything else is the
  // user's own number and is left alone.
  String? _autoFilledWatts;
  String? _autoFilledKwh;

  /// The estimate for the current type + brand. "Other" brands use the
  /// type's general estimate.
  SuggestedLimit? get _suggestedLimit => suggestedLimitFor(
        _selectedType?.label,
        _selectedBrand == kOtherOption ? null : _selectedBrand,
      );

  /// Fills the alert boxes with the estimate for the current type and
  /// brand. A limit nobody sets is a limit that never fires, so the form
  /// starts from a plausible number rather than an empty box — while
  /// keeping any number the user typed themselves.
  void _applySuggestedLimits() {
    final suggestion = _suggestedLimit;
    // No estimate (e.g. "Other"): clear numbers that were only auto-filled
    // for a previously picked type, and leave the user's own alone.
    final watts = suggestion?.maxWatts.toString() ?? '';
    final kwh = suggestion == null ? '' : _formatKwh(suggestion.maxDailyKwh);

    final wattsText = _maxWattsController.text.trim();
    if (wattsText.isEmpty || wattsText == _autoFilledWatts) {
      _maxWattsController.text = watts;
      _autoFilledWatts = watts;
    }

    final kwhText = _maxDailyKwhController.text.trim();
    if (kwhText.isEmpty || kwhText == _autoFilledKwh) {
      _maxDailyKwhController.text = kwh;
      _autoFilledKwh = kwh;
    }
  }

  String _formatKwh(double value) =>
      value == value.roundToDouble() ? value.toStringAsFixed(0) : value.toString();

  /// "Suggested for Daikin Aircon: 1,600 W · 12 kWh/day" under the boxes,
  /// so the estimate stays visible even after the user changes a number.
  String? get _suggestionHint {
    final suggestion = _suggestedLimit;
    final type = _selectedType;
    if (suggestion == null || type == null) return null;
    final brand = (_selectedBrand == null || _selectedBrand == kOtherOption) ? null : _selectedBrand;
    final watts = suggestion.maxWatts.toString().replaceAllMapped(
          RegExp(r'(\d)(?=(\d{3})+$)'),
          (m) => '${m[1]},',
        );
    final label = brand == null ? type.label : "$brand ${type.label}";
    return "Suggested for $label: $watts W · ${_formatKwh(suggestion.maxDailyKwh)} kWh/day";
  }

  /// Parses a limit box. Empty means "no limit", which is written as null
  /// so the check is skipped rather than treated as a ceiling of zero.
  double? _parseLimit(TextEditingController controller) {
    final text = controller.text.trim();
    if (text.isEmpty) return null;
    final value = double.tryParse(text);
    if (value == null || value <= 0) return null;
    return value;
  }

  @override
  void dispose() {
    _deviceIdController.dispose();
    _nameController.dispose();
    _customBrandController.dispose();
    _customRoomController.dispose();
    _customTypeController.dispose();
    _maxWattsController.dispose();
    _maxDailyKwhController.dispose();
    _lifespanController.dispose();
    super.dispose();
  }

  bool get _isLight => _selectedType?.label == "Light";

  /// The devices/{id}/lifespan entries to write on save, as multi-path
  /// update keys. Only lights keep a lifespan: any other type, or an
  /// emptied box, clears it.
  Map<String, Object?> _lifespanUpdate(String deviceId) {
    final path = 'devices/$deviceId/lifespan';
    final hours = _isLight ? _parseLimit(_lifespanController) : null;
    if (hours == null) return {path: null};

    // A first lifespan or a new bulb starts counting from zero. Otherwise
    // only the rating changes, and the hours already used are kept.
    if (_existingLifespan == null || _bulbReplaced) {
      return {
        path: {'hours': hours, 'usedHours': 0, 'installedAt': ServerValue.timestamp},
      };
    }
    return {'$path/hours': hours};
  }

  // ===============================================================
  // SCAN QR (placeholder — wire up a QR scanner package here later)
  // ===============================================================
  void _scanDeviceQr() {
    // TODO: integrate a QR scanner (e.g. mobile_scanner) and set
    // _deviceIdController.text = scannedValue;
    ScaffoldMessenger.of(context).showSnackBar(
      const SnackBar(content: Text("QR scanning not wired up yet")),
    );
  }

  // ===============================================================
  // SAVE — claims the device for the current user in Realtime Database
  // ===============================================================
  Future<void> _handleSave() async {
    // Checked before the form so the message isn't buried under the
    // Brand dropdown's own "pick a type first" error.
    if (_selectedType == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Please select an appliance type")),
      );
      return;
    }
    if (!_formKey.currentState!.validate()) return;

    final user = FirebaseAuth.instance.currentUser;
    if (user == null) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("You need to be signed in to do this")),
      );
      return;
    }

    // Claiming a device writes devices/{id}/ownerId and indexes it under
    // the claimer, so this stays with the household admin. The Appliances
    // page hides the entry points for members; this is the backstop.
    final session = HouseholdSession.current;
    if (session != null && !session.canManageAppliances) {
      ScaffoldMessenger.of(context).showSnackBar(
        const SnackBar(content: Text("Only the household admin can add or edit appliances")),
      );
      return;
    }

    // Normalize the device ID so casing/whitespace differences don't create
    // duplicate entries (e.g. "a1b2c3" vs "A1B2C3").
    final deviceId = _deviceIdController.text.trim().toUpperCase();
    final name = _nameController.text.trim();
    final room = _roomValue;
    final brand = _brandValue;

    setState(() => _isSaving = true);

    final db = FirebaseDatabase.instance.ref();

    try {
      final maxWatts = _parseLimit(_maxWattsController);
      final maxDailyKwh = _parseLimit(_maxDailyKwhController);

      if (_isEditing) {
        // Already claimed and owned — just update the display info.
        await db.update({
          'devices/$deviceId/info': {
            'name': name,
            'room': room,
            'type': _typeValue,
            'brand': brand,
          },
          // null clears a limit, which is what an emptied box means.
          'devices/$deviceId/limits/maxWatts': maxWatts,
          'devices/$deviceId/limits/maxDailyKwh': maxDailyKwh,
          ..._lifespanUpdate(deviceId),
        });

        logActivity(action: ActivityAction.applianceUpdated, target: name);

        if (!mounted) return;
        Navigator.pop(context, true);
        return;
      }

      // 1. Confirm the device actually exists — i.e. the physical unit has
      //    connected to WiFi and published at least once under devices/{id}.
      //    This stops someone from "claiming" a device ID that was never
      //    provisioned or was typed incorrectly.
      final deviceSnapshot = await db.child('devices/$deviceId').get();

      if (!deviceSnapshot.exists) {
        _showError(
          "Device not found. Make sure it's powered on, connected to "
          "WiFi, and the ID is entered correctly.",
        );
        return;
      }

      // 2. Make sure this device isn't already claimed by someone else.
      final ownerSnapshot =
          await db.child('devices/$deviceId/ownerId').get();

      if (ownerSnapshot.exists && ownerSnapshot.value != user.uid) {
        _showError("This device is already registered to another account.");
        return;
      }

      // 3. Write ownership + display info, and index it under this user.
      //    Done as a single multi-path update so it either all succeeds or
      //    all fails together, rather than leaving a half-written state.
      await db.update({
        'devices/$deviceId/ownerId': user.uid,
        'devices/$deviceId/info': {
          'name': name,
          'room': room,
          'type': _typeValue,
          'brand': brand,
        },
        'devices/$deviceId/limits/maxWatts': maxWatts,
        'devices/$deviceId/limits/maxDailyKwh': maxDailyKwh,
        ..._lifespanUpdate(deviceId),
        'users/${user.uid}/appliances/$deviceId': true,
      });

      logActivity(action: ActivityAction.applianceAdded, target: name);

      if (!mounted) return;
      Navigator.pop(context, true); // true = "an appliance was added"
    } catch (e) {
      _showError("Something went wrong: $e");
    } finally {
      if (mounted) setState(() => _isSaving = false);
    }
  }

  // ===============================================================
  // REMOVE — releases the device so it can be claimed again
  //
  // What gets cleared is deliberate:
  //   ownerId   the claim itself; without it anyone can re-add the plug
  //   info      name/room/type, so the next owner doesn't inherit yours
  //   schedule  ESSENTIAL. A schedule left behind keeps running on the
  //             device, switching a plug nobody in this app controls any
  //             more. Removing the appliance has to stop that too.
  //
  // state/telemetry/history stay: they're written by the plug itself and
  // the rules only let the firmware's account touch them. The energy log
  // belongs to the hardware, and it survives being re-claimed.
  //
  // The relay is left exactly as it is. Removing an appliance from an app
  // shouldn't reach out and switch off someone's fridge — so if it was on
  // when it was removed, it stays on.
  // ===============================================================
  Future<void> _handleRemove() async {
    final user = FirebaseAuth.instance.currentUser;
    final deviceId = widget.editDeviceId;
    if (user == null || deviceId == null) return;

    final session = HouseholdSession.current;
    if (session != null && !session.canManageAppliances) {
      _showError("Only the household admin can remove appliances");
      return;
    }

    final confirmed = await _confirmRemoval();
    if (confirmed != true) return;

    setState(() => _isRemoving = true);
    try {
      // One multi-path update: the claim, the details and the household's
      // index entry all go together, so a half-removed appliance can't be
      // left stranded in someone's list.
      await FirebaseDatabase.instance.ref().update({
        'devices/$deviceId/ownerId': null,
        'devices/$deviceId/info': null,
        'devices/$deviceId/schedule': null,
        'devices/$deviceId/limits': null,
        'devices/$deviceId/lifespan': null,
        'devices/$deviceId/wifiReset': null,
        'devices/$deviceId/remote': null,
        'users/${user.uid}/appliances/$deviceId': null,
      });

      logActivity(
        action: ActivityAction.applianceRemoved,
        target: _nameController.text.trim().isEmpty ? deviceId : _nameController.text.trim(),
      );

      if (!mounted) return;
      Navigator.pop(context, true);
    } catch (e) {
      if (!mounted) return;
      setState(() => _isRemoving = false);
      _showError("Couldn't remove the appliance: $e");
    }
  }

  // ===============================================================
  // RESET WIFI — tells the plug to forget its WiFi network and reopen
  // its "HomeSync-XXXX" setup hotspot, e.g. after changing routers.
  // The plug checks devices/{id}/wifiReset every ~10 seconds, clears it
  // and restarts. It's offline until it's set up again on the hotspot,
  // but it stays claimed, so nothing has to be re-added in the app.
  // ===============================================================
  Future<void> _handleResetWifi() async {
    final deviceId = widget.editDeviceId;
    if (deviceId == null) return;

    final session = HouseholdSession.current;
    if (session != null && !session.canManageAppliances) {
      _showError("Only the household admin can reset an appliance's WiFi");
      return;
    }

    final hotspot = "HomeSync-${deviceId.substring(deviceId.length - 4)}";
    final confirmed = await showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          "Reset WiFi?",
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF1F2937)),
        ),
        content: Text(
          "The plug will forget its WiFi network and go offline. Within a few seconds it opens "
          "a setup hotspot called \"$hotspot\".\n\n"
          "Join that hotspot from your phone, tap \"Configure WiFi\", pick your network and enter "
          "its password. The plug then reconnects and stays in your household.",
          style: const TextStyle(fontSize: 13, color: Color(0xFF64748B), height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text("Cancel", style: TextStyle(color: Color(0xFF64748B))),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFF0F766E),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text("Reset WiFi"),
          ),
        ],
      ),
    );
    if (confirmed != true) return;

    setState(() => _isResettingWifi = true);
    try {
      await FirebaseDatabase.instance.ref('devices/$deviceId/wifiReset').set(true);
      if (!mounted) return;
      ScaffoldMessenger.of(context).showSnackBar(
        SnackBar(content: Text("Reset sent. Join \"$hotspot\" to connect it to the new network.")),
      );
    } catch (e) {
      _showError("Couldn't reset WiFi: $e");
    } finally {
      if (mounted) setState(() => _isResettingWifi = false);
    }
  }

  Future<bool?> _confirmRemoval() {
    final name = _nameController.text.trim();
    final label = name.isEmpty ? "this appliance" : name;

    return showDialog<bool>(
      context: context,
      builder: (dialogContext) => AlertDialog(
        backgroundColor: Colors.white,
        shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(20)),
        title: const Text(
          "Remove appliance?",
          style: TextStyle(fontSize: 18, fontWeight: FontWeight.bold, color: Color(0xFF1F2937)),
        ),
        content: Text(
          "$label will be removed from your household, along with its schedule. "
          "The plug itself keeps running — if it's switched on right now, it stays on.\n\n"
          "You can add it back any time with the same Device ID.",
          style: const TextStyle(fontSize: 13, color: Color(0xFF64748B), height: 1.45),
        ),
        actions: [
          TextButton(
            onPressed: () => Navigator.pop(dialogContext, false),
            child: const Text("Cancel", style: TextStyle(color: Color(0xFF64748B))),
          ),
          ElevatedButton(
            style: ElevatedButton.styleFrom(
              backgroundColor: const Color(0xFFDC2626),
              foregroundColor: Colors.white,
              shape: RoundedRectangleBorder(borderRadius: BorderRadius.circular(10)),
            ),
            onPressed: () => Navigator.pop(dialogContext, true),
            child: const Text("Remove"),
          ),
        ],
      ),
    );
  }

  void _showError(String message) {
    if (!mounted) return;
    ScaffoldMessenger.of(context).showSnackBar(
      SnackBar(content: Text(message)),
    );
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFFF8FAFC),

      body: SafeArea(
        child: Column(
          children: [

            // =========================================================
            // HEADER
            // =========================================================
            Container(
              width: double.infinity,
              color: Colors.white,
              padding: const EdgeInsets.fromLTRB(12, 14, 20, 16),

              child: Row(
                children: [

                  IconButton(
                    onPressed: () => Navigator.pop(context),
                    icon: const Icon(
                      Icons.arrow_back,
                      color: Color(0xFF1F2937),
                    ),
                  ),

                  const SizedBox(width: 4),

                  Text(
                    _isEditing ? "Edit Appliance" : "Add Appliance",
                    style: const TextStyle(
                      fontSize: 20,
                      fontWeight: FontWeight.bold,
                      color: Color(0xFF1F2937),
                    ),
                  ),
                ],
              ),
            ),

            // =========================================================
            // FORM
            // =========================================================
            Expanded(
              child: _isLoadingExisting
                  ? const Center(child: CircularProgressIndicator())
                  : SingleChildScrollView(
                padding: const EdgeInsets.fromLTRB(20, 24, 20, 24),

                child: Form(
                  key: _formKey,
                  child: Column(
                    crossAxisAlignment: CrossAxisAlignment.start,
                    children: [

                      // =================================================
                      // DEVICE ID
                      // =================================================
                      const Text(
                        "Device ID",
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF4B5563),
                        ),
                      ),

                      const SizedBox(height: 8),

                      TextFormField(
                        controller: _deviceIdController,
                        textCapitalization: TextCapitalization.characters,
                        readOnly: _isEditing,
                        style: TextStyle(
                          color: _isEditing ? const Color(0xFF94A3B8) : null,
                        ),
                        decoration: InputDecoration(
                          hintText: "e.g. A1B2C3D4E5F6",

                          filled: true,
                          fillColor: _isEditing ? const Color(0xFFF1F5F9) : Colors.white,

                          suffixIcon: _isEditing
                              ? null
                              : IconButton(
                                  onPressed: _scanDeviceQr,
                                  icon: const Icon(
                                    Icons.qr_code_scanner,
                                    color: Color(0xFF0F766E),
                                  ),
                                ),

                          border: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                            borderSide: const BorderSide(
                              color: Color(0xFFE2E8F0),
                            ),
                          ),

                          enabledBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                            borderSide: const BorderSide(
                              color: Color(0xFFE2E8F0),
                            ),
                          ),

                          focusedBorder: OutlineInputBorder(
                            borderRadius: BorderRadius.circular(16),
                            borderSide: const BorderSide(
                              color: Color(0xFF0F766E),
                              width: 1.5,
                            ),
                          ),

                          contentPadding: const EdgeInsets.symmetric(
                            horizontal: 18,
                            vertical: 16,
                          ),
                        ),
                        validator: (value) {
                          if (value == null || value.trim().isEmpty) {
                            return "Enter the device ID printed on the plug";
                          }
                          return null;
                        },
                      ),

                      const SizedBox(height: 4),

                      Padding(
                        padding: const EdgeInsets.only(left: 4),
                        child: Text(
                          _isEditing
                              ? "Device ID can't be changed after adding"
                              : "Found on the label of your smart plug, or tap the scan icon",
                          style: const TextStyle(
                            fontSize: 11,
                            color: Color(0xFF94A3B8),
                          ),
                        ),
                      ),

                      const SizedBox(height: 26),

                      // =================================================
                      // APPLIANCE TYPE
                      // =================================================
                      const Text(
                        "Appliance Type",
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF4B5563),
                        ),
                      ),

                      const SizedBox(height: 12),

                      GridView.count(
                        crossAxisCount: 4,
                        shrinkWrap: true,
                        physics: const NeverScrollableScrollPhysics(),
                        mainAxisSpacing: 12,
                        crossAxisSpacing: 12,
                        childAspectRatio: 0.85,
                        children: kApplianceTypes.map((type) {
                          final selected = _selectedType == type;

                          return GestureDetector(
                            onTap: _isBusy ? null : () => _selectType(type),
                            child: Column(
                              children: [
                                Container(
                                  width: 56,
                                  height: 56,
                                  decoration: BoxDecoration(
                                    color: selected
                                        ? const Color(0xFF0F766E)
                                        : Colors.white,
                                    borderRadius:
                                        BorderRadius.circular(16),
                                    border: Border.all(
                                      color: selected
                                          ? const Color(0xFF0F766E)
                                          : const Color(0xFFE2E8F0),
                                      width: selected ? 0 : 1,
                                    ),
                                  ),
                                  child: Icon(
                                    type.icon,
                                    color: selected
                                        ? Colors.white
                                        : const Color(0xFF64748B),
                                    size: 24,
                                  ),
                                ),
                                const SizedBox(height: 6),
                                Text(
                                  type.label,
                                  textAlign: TextAlign.center,
                                  style: TextStyle(
                                    fontSize: 11,
                                    fontWeight: selected
                                        ? FontWeight.bold
                                        : FontWeight.normal,
                                    color: selected
                                        ? const Color(0xFF0F766E)
                                        : const Color(0xFF64748B),
                                  ),
                                ),
                              ],
                            ),
                          );
                        }).toList(),
                      ),

                      // "Other": the user names the appliance type.
                      if (_isOtherType(_selectedType)) ...[
                        const SizedBox(height: 14),
                        TextFormField(
                          controller: _customTypeController,
                          textCapitalization: TextCapitalization.words,
                          maxLength: 30,
                          decoration: _fieldDecoration("What is this appliance? (e.g. Rice Cooker)")
                              .copyWith(counterText: ""),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return "Enter what type of appliance this is";
                            }
                            return null;
                          },
                        ),
                      ],

                      const SizedBox(height: 26),

                      // =================================================
                      // BRAND (only brands that make the selected type;
                      // typed in for "Other", which has no brand list)
                      // =================================================
                      _fieldLabel("Brand"),

                      const SizedBox(height: 8),

                      if (!_isOtherType(_selectedType))
                      DropdownButtonFormField<String>(
                        // Rebuilt when the type changes so the cleared
                        // brand actually shows as cleared.
                        key: ValueKey('brand_${_selectedType?.label}'),
                        initialValue: _selectedBrand,
                        isExpanded: true,
                        borderRadius: BorderRadius.circular(16),
                        dropdownColor: Colors.white,
                        decoration: _fieldDecoration(
                          _selectedType == null ? "Select an appliance type first" : "Select brand",
                        ),
                        items: _selectedType == null
                            ? null
                            : [
                                for (final brand in _brandsFor(_selectedType))
                                  DropdownMenuItem(value: brand, child: Text(brand)),
                                const DropdownMenuItem(
                                  value: kOtherOption,
                                  child: Text("Other (type brand)"),
                                ),
                              ],
                        onChanged: _isBusy
                            ? null
                            : (value) => setState(() {
                                  _selectedBrand = value;
                                  if (value != kOtherOption) _customBrandController.clear();
                                  _applySuggestedLimits();
                                }),
                        validator: (value) {
                          if (_selectedType == null) return "Select an appliance type first";
                          if (value == null) return "Select a brand";
                          return null;
                        },
                      ),

                      if (_selectedBrand == kOtherOption) ...[
                        if (!_isOtherType(_selectedType)) const SizedBox(height: 10),
                        TextFormField(
                          controller: _customBrandController,
                          textCapitalization: TextCapitalization.words,
                          decoration: _fieldDecoration("Enter the brand"),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return "Enter the brand of this appliance";
                            }
                            return null;
                          },
                        ),
                      ],

                      const SizedBox(height: 26),

                      // =================================================
                      // ROOM
                      // =================================================
                      _fieldLabel("Room"),

                      const SizedBox(height: 8),

                      DropdownButtonFormField<String>(
                        initialValue: _selectedRoom,
                        isExpanded: true,
                        borderRadius: BorderRadius.circular(16),
                        dropdownColor: Colors.white,
                        decoration: _fieldDecoration("Select room"),
                        items: [
                          for (final room in kRooms)
                            DropdownMenuItem(value: room, child: Text(room)),
                          const DropdownMenuItem(
                            value: kOtherOption,
                            child: Text("Other (type room)"),
                          ),
                        ],
                        onChanged: _isBusy
                            ? null
                            : (value) => setState(() {
                                  _selectedRoom = value;
                                  if (value != kOtherOption) _customRoomController.clear();
                                }),
                        validator: (value) => value == null ? "Select which room this is in" : null,
                      ),

                      if (_selectedRoom == kOtherOption) ...[
                        const SizedBox(height: 10),
                        TextFormField(
                          controller: _customRoomController,
                          textCapitalization: TextCapitalization.words,
                          decoration: _fieldDecoration("Enter the room"),
                          validator: (value) {
                            if (value == null || value.trim().isEmpty) {
                              return "Enter which room this is in";
                            }
                            return null;
                          },
                        ),
                      ],

                      const SizedBox(height: 26),

                      // =================================================
                      // APPLIANCE NAME
                      // =================================================
                      const Text(
                        "Appliance Name",
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF4B5563),
                        ),
                      ),

                      const SizedBox(height: 8),

                      TextFormField(
                        controller: _nameController,
                        decoration: _fieldDecoration("e.g. Living Room Aircon"),
                        validator: (value) {
                          if (value == null || value.trim().isEmpty) {
                            return "Give this appliance a name";
                          }
                          return null;
                        },
                      ),

                      const SizedBox(height: 26),

                      // =================================================
                      // HIGH CONSUMPTION LIMITS
                      // =================================================
                      const Text(
                        "Alert me when it goes over",
                        style: TextStyle(
                          fontSize: 14,
                          fontWeight: FontWeight.w600,
                          color: Color(0xFF4B5563),
                        ),
                      ),

                      const SizedBox(height: 4),

                      const Text(
                        "Leave a box empty to skip that check.",
                        style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                      ),

                      const SizedBox(height: 10),

                      Row(
                        children: [
                          Expanded(
                            child: TextFormField(
                              controller: _maxWattsController,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              decoration: _fieldDecoration("e.g. 1500").copyWith(
                                labelText: "Power",
                                labelStyle: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                                suffixText: "W",
                              ),
                              validator: (value) => _validateLimit(value, 5000, "watts"),
                            ),
                          ),
                          const SizedBox(width: 12),
                          Expanded(
                            child: TextFormField(
                              controller: _maxDailyKwhController,
                              keyboardType: const TextInputType.numberWithOptions(decimal: true),
                              decoration: _fieldDecoration("e.g. 3.5").copyWith(
                                labelText: "Per day",
                                labelStyle: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                                suffixText: "kWh",
                              ),
                              validator: (value) => _validateLimit(value, 500, "kWh"),
                            ),
                          ),
                        ],
                      ),

                      if (_suggestionHint != null) ...[
                        const SizedBox(height: 8),
                        Row(
                          crossAxisAlignment: CrossAxisAlignment.start,
                          children: [
                            const Padding(
                              padding: EdgeInsets.only(top: 1),
                              child: Icon(Icons.info_outline, size: 14, color: Color(0xFF0F766E)),
                            ),
                            const SizedBox(width: 6),
                            Expanded(
                              child: Text(
                                _suggestionHint!,
                                style: const TextStyle(fontSize: 11, color: Color(0xFF0F766E)),
                              ),
                            ),
                          ],
                        ),
                      ],

                      // =================================================
                      // BULB LIFESPAN (lights only)
                      // =================================================
                      if (_isLight) ...[
                        const SizedBox(height: 26),
                        _fieldLabel("Expected lifespan"),
                        const SizedBox(height: 4),
                        const Text(
                          "The rated hours on the bulb's box (LEDs are usually 15,000–25,000). "
                          "Hours only count while the light is switched on, and you'll get an "
                          "alert when 10% is left. Leave empty to skip.",
                          style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8), height: 1.4),
                        ),
                        const SizedBox(height: 10),
                        TextFormField(
                          controller: _lifespanController,
                          keyboardType: TextInputType.number,
                          decoration: _fieldDecoration("e.g. 15000").copyWith(
                            labelText: "Lifespan",
                            labelStyle: const TextStyle(fontSize: 12, color: Color(0xFF94A3B8)),
                            suffixText: "hours",
                          ),
                          validator: (value) => _validateLimit(value, 200000, "hours"),
                        ),
                        if (_existingLifespan != null) ...[
                          const SizedBox(height: 12),
                          _lifespanProgress(_existingLifespan!),
                        ],
                      ],

                      // =================================================
                      // REMOTE CONTROL (editing only — the device ID has
                      // to be claimed before buttons can hang off it)
                      // =================================================
                      if (_isEditing) ...[
                        const SizedBox(height: 26),
                        Row(
                          children: [
                            const Icon(Icons.settings_remote, size: 18, color: Color(0xFF0F766E)),
                            const SizedBox(width: 6),
                            _fieldLabel("Remote Control"),
                          ],
                        ),
                        const SizedBox(height: 4),
                        const Text(
                          "Copy this appliance's infrared remote using the HomeSync IR hub. "
                          "The hub needs a clear view of the appliance. Changes here are saved right away.",
                          style: TextStyle(fontSize: 11, color: Color(0xFF94A3B8)),
                        ),
                        const SizedBox(height: 12),
                        Container(
                          width: double.infinity,
                          padding: const EdgeInsets.all(14),
                          decoration: BoxDecoration(
                            color: const Color(0xFFF8FAFC),
                            borderRadius: BorderRadius.circular(16),
                            border: Border.all(color: const Color(0xFFE2E8F0)),
                          ),
                          child: RemoteControlPanel(
                            deviceId: widget.editDeviceId!,
                            applianceName: _nameController.text.trim().isEmpty
                                ? "this appliance"
                                : _nameController.text.trim(),
                          ),
                        ),
                      ],

                      const SizedBox(height: 40),

                      // =================================================
                      // SAVE BUTTON
                      // =================================================
                      SizedBox(
                        width: double.infinity,
                        height: 56,
                        child: ElevatedButton(
                          onPressed: _isBusy ? null : _handleSave,
                          style: ElevatedButton.styleFrom(
                            backgroundColor: const Color(0xFF0F766E),
                            foregroundColor: Colors.white,
                            elevation: 4,
                            shape: RoundedRectangleBorder(
                              borderRadius: BorderRadius.circular(30),
                            ),
                          ),
                          child: _isSaving
                              ? const SizedBox(
                                  width: 22,
                                  height: 22,
                                  child: CircularProgressIndicator(
                                    color: Colors.white,
                                    strokeWidth: 2,
                                  ),
                                )
                              : Text(
                                  _isEditing ? "Save Changes" : "Add Appliance",
                                  style: const TextStyle(
                                    fontSize: 16,
                                    fontWeight: FontWeight.bold,
                                  ),
                                ),
                        ),
                      ),

                      const SizedBox(height: 12),

                      // =================================================
                      // CANCEL
                      // =================================================
                      SizedBox(
                        width: double.infinity,
                        height: 56,
                        child: TextButton(
                          onPressed:
                              _isBusy ? null : () => Navigator.pop(context),
                          child: const Text(
                            "Cancel",
                            style: TextStyle(
                              fontSize: 15,
                              fontWeight: FontWeight.w600,
                              color: Color(0xFF64748B),
                            ),
                          ),
                        ),
                      ),

                      // =================================================
                      // REMOVE (editing an existing appliance only)
                      // =================================================
                      if (_isEditing) ...[
                        const SizedBox(height: 4),
                        SizedBox(
                          width: double.infinity,
                          height: 56,
                          child: OutlinedButton.icon(
                            onPressed: _isBusy ? null : _handleResetWifi,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFF0F766E),
                              side: const BorderSide(color: Color(0xFF99D5CF)),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(30),
                              ),
                            ),
                            icon: _isResettingWifi
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      color: Color(0xFF0F766E),
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.wifi_off_outlined, size: 19),
                            label: const Text(
                              "Reset WiFi",
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                        const SizedBox(height: 12),
                        SizedBox(
                          width: double.infinity,
                          height: 56,
                          child: OutlinedButton.icon(
                            onPressed: _isBusy ? null : _handleRemove,
                            style: OutlinedButton.styleFrom(
                              foregroundColor: const Color(0xFFDC2626),
                              side: const BorderSide(color: Color(0xFFFECACA)),
                              shape: RoundedRectangleBorder(
                                borderRadius: BorderRadius.circular(30),
                              ),
                            ),
                            icon: _isRemoving
                                ? const SizedBox(
                                    width: 18,
                                    height: 18,
                                    child: CircularProgressIndicator(
                                      color: Color(0xFFDC2626),
                                      strokeWidth: 2,
                                    ),
                                  )
                                : const Icon(Icons.delete_outline, size: 19),
                            label: const Text(
                              "Remove Appliance",
                              style: TextStyle(
                                fontSize: 15,
                                fontWeight: FontWeight.w600,
                              ),
                            ),
                          ),
                        ),
                      ],
                    ],
                  ),
                ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  /// Blank is valid — it means the check is off.
  String? _validateLimit(String? value, double max, String unit) {
    final text = (value ?? '').trim();
    if (text.isEmpty) return null;
    final parsed = double.tryParse(text);
    if (parsed == null) return "Enter a number";
    if (parsed <= 0) return "Must be more than 0";
    if (parsed > max) return "Too high (max ${max.toStringAsFixed(0)} $unit)";
    return null;
  }

  /// "1,240 of 15,000 h used" with a bar, plus the new-bulb checkbox.
  /// Shown only when editing a light that already has a lifespan.
  Widget _lifespanProgress(LightLifespan lifespan) {
    String fmt(double h) => h.toStringAsFixed(0).replaceAllMapped(
          RegExp(r'(\d)(?=(\d{3})+$)'),
          (m) => '${m[1]},',
        );
    final low = lifespan.isLow;
    final accent = low ? const Color(0xFFF59E0B) : const Color(0xFF0F766E);
    final usedFraction = (lifespan.usedHours / lifespan.hours).clamp(0.0, 1.0);

    return Container(
      padding: const EdgeInsets.fromLTRB(12, 10, 12, 4),
      decoration: BoxDecoration(
        color: low ? const Color(0xFFFFFBEB) : const Color(0xFFF0FDFA),
        borderRadius: BorderRadius.circular(12),
        border: Border.all(color: low ? const Color(0xFFFDE68A) : const Color(0xFFCCFBF1)),
      ),
      child: Column(
        crossAxisAlignment: CrossAxisAlignment.start,
        children: [
          Text(
            _bulbReplaced
                ? "Count restarts from 0 when you save"
                : "${fmt(lifespan.usedHours)} of ${fmt(lifespan.hours)} h used · "
                    "${fmt(lifespan.remainingHours)} h left",
            style: TextStyle(fontSize: 12, fontWeight: FontWeight.w600, color: accent),
          ),
          const SizedBox(height: 8),
          ClipRRect(
            borderRadius: BorderRadius.circular(4),
            child: LinearProgressIndicator(
              value: _bulbReplaced ? 0 : usedFraction,
              minHeight: 6,
              backgroundColor: Colors.white,
              valueColor: AlwaysStoppedAnimation(accent),
            ),
          ),
          CheckboxListTile(
            value: _bulbReplaced,
            onChanged: _isBusy ? null : (v) => setState(() => _bulbReplaced = v ?? false),
            contentPadding: EdgeInsets.zero,
            dense: true,
            controlAffinity: ListTileControlAffinity.leading,
            activeColor: const Color(0xFF0F766E),
            title: const Text(
              "I replaced the bulb",
              style: TextStyle(fontSize: 12, color: Color(0xFF4B5563)),
            ),
          ),
        ],
      ),
    );
  }

  Widget _fieldLabel(String text) {
    return Text(
      text,
      style: const TextStyle(
        fontSize: 14,
        fontWeight: FontWeight.w600,
        color: Color(0xFF4B5563),
      ),
    );
  }

  InputDecoration _fieldDecoration(String hint) {
    return InputDecoration(
      hintText: hint,
      filled: true,
      fillColor: Colors.white,
      border: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
      ),
      enabledBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: const BorderSide(color: Color(0xFFE2E8F0)),
      ),
      focusedBorder: OutlineInputBorder(
        borderRadius: BorderRadius.circular(16),
        borderSide: const BorderSide(color: Color(0xFF0F766E), width: 1.5),
      ),
      contentPadding: const EdgeInsets.symmetric(
        horizontal: 18,
        vertical: 16,
      ),
    );
  }
}
