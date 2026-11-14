# GlucoseBar

GlucoseBar is a macOS 14+ Menu Bar application for monitoring your or your loved ones CGM readings at a glance.

You can download GlucoseBar from the [releases section](https://github.com/t1dtools/GlucoseBar/releases) here on GitHub, or from the [macOS App Store](https://apps.apple.com/app/glucosebar/id6468110131).

## CGM Providers

Name | Supported | Notes
----|----|----
Nightscout | ✅ | Uses APIv3, and thus does not make use of your API secret, but instead a token.
Nocturne | ✅ | Uses Nocturne's native v4 API, and signs in with Nocturne's own OAuth through a device code.
Dexcom Share | ✅ | Use your Dexcom account credentials, and ensure you have at least one follower.
Libre LinkUp | 🛑 | Abbott is deprecating the API used for this and have not published a replacement yet. Once a new API is available this can be explored again.

If you have requests for any other CGM data providers, please get in touch through a ticket.

## Call for Translations

GlucoseBar is available in the following languages currently:

- English
- French
- Danish

[![Crowdin](https://badges.crowdin.net/glucosebar/localized.svg)](https://crowdin.com/project/glucosebar)

If you would like to help translate GlucoseBar into your language, please send an email to glucosebar@t1d.tools with the language you would like to help with, and we can take it from there.

## Debugging

To enable debug mode open a terminal emulator and run the following command: `defaults write t1d.tools.GlucoseBar debugMode -bool YES`

After running the command, restart GlucoseBar and you will now see debug UI in the settings. Share the file after triggering the issue you want to report.

### Translators

This is a list of our amazing translators who have helped make GlucoseBar available in multiple languages:

Name | Languages |  |
----|----|----
Corentin Cras-Méneur | French | [cortig.net](https://www.cortig.net/localisations), Mastodon: @cortig@mastodon.social, BlueSky: @cortig
Andreas Stokholm | Danish, English | [@AndreasStokholm](https://github.com/AndreasStokholm)

## Readings from  Nightscout

To configure nightscout, input your Nightscout instance URL with no path. Eg. `https://my.ns.service.com`. If you use a non-standard port, add that after the domain `http://my.ns.service.com:1337`.

For the Token field, you need to create a token (referred to as `subjects` in the Nightscout admin console) in nightscout with the `readable` permission.

### Trio & AAPS integration

The 1.3.0 release of GlucoseBar adds support for the algorithmic output from the [Trio project](https://github.com/nightscout/trio). If you are using Trio or AAPS as the AID system for your insulin delivery, you can now see some of the algorithmic output in GlucoseBar, presented in a familiar way by enabling the integration in the Nightscout CGM settings screen.

### Loop Integration

The 1.3.1 release of GlucoseBar adds support for the looping data produced by [Loop](https://github.com/LoopKit/Loop). Similarly to how Trio and AAPS expose algorithmic data through Nightscout, Loop is now also supported. Enable it in the Nightscout CGM settings screen.

## Readings from Nocturne

GlucoseBar reads from your own Nocturne tenant through Nocturne's native v4 API, rather than through its Nightscout compatibility layer. To configure it, input the URL of your tenant with no path, eg. `https://dev.example.com`. If you use a non-standard port, add that after the domain `https://dev.example.com:8080`.

Press Sign in. GlucoseBar shows you a device code and a button that opens Nocturne's approval page for it. Approve the code Nocturne shows you there: it is the same code, and approving it is what lets GlucoseBar read from the instance you signed in to. A sign-in is stored in the macOS keychain, and GlucoseBar renews it on its own; you only do this once per tenant.

Once signed in, GlucoseBar reads your sensor glucose, plus the algorithmic output if you are looping: insulin on board, carbs on board, eventual glucose, forecast curves and the enacted basal rate. It also reads boluses, temp basals and carb entries for the popover's treatment chart.

Nocturne access is read-only. GlucoseBar asks for the `glucose.read`, `devices.read` and `treatments.read` scopes and nothing else, so it cannot deliver a bolus, set a temp basal, log carbs or change any of your pump or profile settings. It also polls, rather than holding a live connection, so a new reading shows up at the next poll rather than the moment it arrives.

To revoke access, sign out of Nocturne in the Nocturne CGM settings screen, which revokes the grant and clears the stored sign-in. You can also remove the GlucoseBar entry from the list of authorized apps in your Nocturne account settings; GlucoseBar then reports that its sign-in was revoked until you sign in again.

## Readings from Dexcom Share

To get up and running with Dexcom Share, please ensure you already have a follower set up using the normal Dexcom Share flow. Once that prerequisite is met, please continue using your normal Dexcom credentials. Remember to select the correct region.

## Building from Source

**Requirements:** Xcode 15 or later, macOS 14 or later.

```
git clone https://github.com/t1dtools/GlucoseBar.git
open GlucoseBar/GlucoseBar.xcodeproj
```

### Running the tests

The `GlucoseBarTests` target covers provider response decoding, settings
persistence and migration, and URL validation. Run it with:

```
xcodebuild -project GlucoseBar.xcodeproj -scheme GlucoseBar \
  -destination 'platform=macOS' test
```

The tests run against a scratch `UserDefaults` suite, so they never touch your
own GlucoseBar settings. The same build and test run happens in CI on every pull
request (see `.github/workflows/ci.yml`).

## Disclaimer

GlucoseBar is for monitoring purposes only. Do not use the data from GlucoseBar for medical decisions.

See the full disclaimer in the [medical disclaimer](medical-disclaimer.txt).
