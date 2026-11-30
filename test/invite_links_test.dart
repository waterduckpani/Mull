import 'package:flutter_test/flutter_test.dart';
import 'package:mull/data/remote/invite_links.dart';

/// Which addresses are Mull links, and what code they carry.
void main() {
  String? code(String url) => InviteLinks.codeIn(Uri.parse(url));

  test('the link the app makes reads back as its own code', () {
    expect(code(InviteLinks.url('abcdefgh23').toString()), 'abcdefgh23');
  });

  test('bare domain, trailing slash, query and capitals all still work', () {
    expect(code('https://mullapp.in/i/abcdefgh23'), 'abcdefgh23');
    expect(code('https://www.mullapp.in/i/abcdefgh23/'), 'abcdefgh23');
    expect(code('https://www.mullapp.in/i/ABCDEFGH23?utm=wa'), 'abcdefgh23');
  });

  test('anything else is not a Mull link', () {
    expect(code('https://www.mullapp.in/'), isNull);
    expect(code('https://www.mullapp.in/privacy.html'), isNull);
    expect(code('https://www.mullapp.in/i/short'), isNull);
    expect(code('https://www.mullapp.in/i/abcdefgh23/extra'), isNull);
    expect(code('https://evil.example/i/abcdefgh23'), isNull);
    expect(code('https://mullapp.in.evil.example/i/abcdefgh23'), isNull);
    // Look-alikes the codes never use: 0, 1, l, o.
    expect(code('https://www.mullapp.in/i/abcdefgh01'), isNull);
  });

  test('a link pasted inside a message is found', () {
    expect(
      InviteLinks.codeInText('Add me on Mull so we can split bills: https://www.mullapp.in/i/abcdefgh23'),
      'abcdefgh23',
    );
    expect(InviteLinks.codeInText('mullapp.in/i/abcdefgh23'), 'abcdefgh23');
    expect(InviteLinks.codeInText('friend@example.com'), isNull);
  });
  test('the code rides through a Play install as the referrer', () {
    expect(InviteLinks.codeInReferrer('utm_source=whatsapp&i=abcdefgh23'), 'abcdefgh23');
    expect(InviteLinks.codeInReferrer('i=ABCDEFGH23'), 'abcdefgh23');
    expect(InviteLinks.codeInReferrer('utm_source=google-play&utm_medium=organic'), isNull);
    expect(InviteLinks.codeInReferrer('i=short'), isNull);
    expect(InviteLinks.codeInReferrer(''), isNull);
  });
}
