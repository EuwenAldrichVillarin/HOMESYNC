## Homesync Use of AI tools

**Before Claude Code (October 2026)**
The first version of the app was committed by the developer: household
admin and member accounts with permissions, profiles, schedules, the control
log, high-consumption alerts, email/Google/Facebook sign-in, and the README.

**With Claude Code (November 2026 onward)**
From November 13, 2026, new code was written by Claude Code. That
covers:

- the WiFi setup portal for the plug, and Reset WiFi
- Add Appliance improvements: brand/room dropdowns, suggested limits, and
  the "Other" type
- Energy Report features: Hour and Date Range views, Change rate, the chart
  zoom modal, peso toggles, and PDF export
- the app rename to HomeSync, the shared navbar, and layout fixes
- IR remote control and the ESP32 IR hub firmware

Where, in the code
| Change | Location |
| WiFi setup portal and reset | `firmware/esp32_smart_plug/esp32_smart_plug.ino` lines 714–783 |
| Reset WiFi button | `lib/add_appliance.dart` lines 550–608 |
| Type, brand and room lists | `lib/add_appliance.dart` lines 22–97 |
| Suggested limits | `lib/add_appliance.dart` lines 268–287 |
| PDF export | `lib/report.dart` lines 400–460; `lib/report_pdf.dart` lines 70–234 |
| Chart zoom modal | `lib/report.dart` lines 933–1149 |
| Change rate dialog | `lib/rate_dialog.dart` lines 11–76|
| Shared navbar | `lib/app_nav_bar.dart` lines 3–69 |
| IR remote | `lib/ir_remote.dart` lines 67–152; `firmware/esp32_ir_hub/esp32_ir_hub.ino` lines 170–367 |


**The developer's role**
The developer decided what to build and how it should behave. They also
reviewed and accepted each change, ran the app and firmware, reported
problems back for fixing, and own the hardware, Firebase project and
deployment.
