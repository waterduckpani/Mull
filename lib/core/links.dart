/// Mull's pages on the web. Source in `../site/`, next to this app, not in it.
library;

import 'package:url_launcher/url_launcher.dart';

class MullLinks {
  /// Build 44 and earlier have mull.oblunestudio.com built in; it 308s here,
  /// so that redirect has to outlive every install of them.
  static const site = 'https://www.mullapp.in';
  static final privacy = Uri.parse('$site/privacy.html');
  static final terms = Uri.parse('$site/terms.html');
  static final support = Uri.parse('$site/support.html');

  /// Where an invite sends people: straight to the App Store, not the site,
  /// so it is one tap to Get. `ct=app-invite` is an App Store Connect campaign
  /// token, so installs from invites show up on their own line under
  /// App Analytics → Sources, next to the Instagram ads (`ct=meta-…`).
  /// Android is a closed test, so there is no Play link to send yet.
  static const download =
      'https://apps.apple.com/app/apple-store/id6814438714?pt=129470064&ct=app-invite&mt=8';

  /// The same, on WhatsApp reminders and summaries sent to people who are not
  /// on Mull: its own campaign, so those installs can be told apart.
  static const fromReminder =
      'https://apps.apple.com/app/apple-store/id6814438714?pt=129470064&ct=reminder&mt=8';

  /// In Safari's in-app sheet, so reading the policy does not leave Mull.
  static Future<void> open(Uri page) async {
    try {
      await launchUrl(page, mode: LaunchMode.inAppBrowserView);
    } catch (_) {
      // No browser to hand it to. Nothing useful to say about it.
    }
  }
}
