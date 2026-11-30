import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/poker.dart';
import '../../data/store.dart';
import '../../ui/icons.dart';
import '../../ui/page.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';
import 'chip_settings_sheet.dart';
import 'game_screen.dart';

/// "Stacks add up ✓", "₹100 missing", "₹60 too much": the stacks against
/// what was paid in, in rupees.
String checkLine(ChipCheck check) => switch (check.gapChips) {
  0 => 'Stacks add up ✓',
  < 0 => '${inr(-check.gapRupees)} missing',
  _ => '${inr(check.gapRupees)} too much',
};

/// A typed stack in rupees. "₹1,200", "1200", "1,20" (mid-edit) and "0" all
/// read; empty, or anything that is not digits, is no count yet.
///
/// Lenient on purpose. The field is prefilled with "₹1,200" and every
/// keystroke goes through here, so a strict shape refused the "₹1,20" that a
/// backspace makes and the count could never be corrected in place.
int? _rupees(String typed) {
  final digits = typed.replaceAll(RegExp('[₹, ]'), '');
  if (digits.isEmpty || !RegExp(r'^[0-9]+$').hasMatch(digits)) return null;
  final value = int.tryParse(digits);
  return value != null && value <= kMaxAmount ? value : null;
}

/// What the stack field lets through while typing: a rupee sign, digits and
/// commas, in any half-finished arrangement. The value is read by [_rupees].
bool _typeable(String text) =>
    RegExp(r'^₹?[0-9,]*$').hasMatch(text) && text.replaceAll(RegExp('[₹,]'), '').length <= 9;


/// The end of the night in two steps: count every stack, then see who pays
/// whom and finish.
///
/// Every count is saved as it is typed, so a count made on someone else's
/// phone shows up here, and nothing is lost if the screen closes.
class CountFlow extends StatefulWidget {
  const CountFlow({super.key, required this.groupId, required this.gameId});

  final String groupId;
  final String gameId;

  @override
  State<CountFlow> createState() => _CountFlowState();
}

class _CountFlowState extends State<CountFlow> {
  int _step = 0;
  bool _split = false;
  final _fields = <String, TextEditingController>{};
  final _focus = <String, FocusNode>{};
  final _byColour = <String, Map<String, int>>{};

  @override
  void dispose() {
    for (final f in _fields.values) {
      f.dispose();
    }
    for (final f in _focus.values) {
      f.dispose();
    }
    super.dispose();
  }

  /// A stack's field, showing what the store has for it unless someone is
  /// typing in it: a count made on another phone lands here when it syncs.
  TextEditingController _field(PokerCashOut? counted, String id) {
    final field = _fields.putIfAbsent(id, TextEditingController.new);
    final want = counted == null ? '' : inr(counted.chips);
    if (!(_focus[id]?.hasFocus ?? false) && field.text != want) {
      field.value = TextEditingValue(text: want, selection: TextSelection.collapsed(offset: want.length));
    }
    return field;
  }

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    final group = store.groupById(widget.groupId);
    final game = group?.gameById(widget.gameId);
    if (group == null || game == null || !game.live) return leaveIfGone(context);
    if (_step == 1) {
      final counted = group.cashOutsFor(game.id).map((c) => c.memberId).toSet();
      if (!store.playersIn(group, game).every(counted.contains)) {
        _step = 0;
        _split = false;
      }
    }
    // Back from the results is back to the counts, on Android's back button
    // as on the screen's own.
    return PopScope(
      canPop: _step == 0,
      onPopInvokedWithResult: (didPop, _) {
        if (!didPop) setState(() => _step = 0);
      },
      child: _step == 0 ? _count(context, group, game) : _results(context, group, game),
    );
  }

  Widget _count(BuildContext context, Group group, PokerGame game) {
    final store = context.store;
    final c = context.c;
    final me = group.you?.id;
    final players = store.playersIn(group, game)..sort((a, b) => (a == me ? 0 : 1).compareTo(b == me ? 0 : 1));
    final counted = {for (final x in group.cashOutsFor(game.id)) x.memberId: x};
    final check = chipCheck(game, group.buyInsFor(game.id), group.cashOutsFor(game.id));
    final everyone = players.every(counted.containsKey);

    return MullPage(
      glow: const GlowSpec(size: 440, top: -160, right: -150),
      header: const DetailBar(label: '1 of 2'),
      bottom: PillButton(
        'Next',
        glyph: MullGlyph.chevronRight,
        glyphTrailing: true,
        onTap: everyone ? () => setState(() => _step = 1) : null,
      ),
      children: [
        PageTitle(
          'Count chips',
          subtitle: everyone ? checkLine(check) : '${counted.length} of ${players.length} counted',
          padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0),
        ),
        if (everyone)
          const SizedBox.shrink()
        else
          Padding(
            padding: const EdgeInsets.fromLTRB(Gutter.text, 10, Gutter.text, 0),
            child: Text(checkLine(check), style: MullType.caption(c.ink3, size: 12.5)),
          ),
        const SizedBox(height: 18),
        for (final id in players)
          if (group.memberById(id) case final m?)
            _stack(context, group, game, m, counted[id], you: id == me),
      ],
    );
  }

  Widget _stack(BuildContext context, Group group, PokerGame game, Member m, PokerCashOut? counted, {required bool you}) {
    final store = context.store;
    final c = context.c;
    final name = store.shortName(m);
    final byColour = game.chipSet.isNotEmpty && (counted == null || counted.breakdown != null);

    void save(int chips, {Map<String, int>? breakdown}) =>
        store.countStack(group, game, m.id, chips, breakdown: breakdown);

    return Padding(
      padding: const EdgeInsets.fromLTRB(Gutter.card, 0, Gutter.card, 10),
      child: Surface(
        padding: const EdgeInsets.fromLTRB(22, 16, 16, 18),
        child: Column(
          crossAxisAlignment: CrossAxisAlignment.stretch,
          children: [
            Row(
              children: [
                Expanded(child: Text(you ? 'Your stack' : name, style: MullType.cardTitle(c.ink, size: 16))),
                Semantics(
                  container: true,
                  label: '$name busted',
                  button: true,
                  excludeSemantics: true,
                  child: InlineButton(
                    'Busted',
                    filled: false,
                    height: 34,
                    onTap: () {
                      HapticFeedback.selectionClick();
                      _fields[m.id]?.text = inr(0);
                      FocusManager.instance.primaryFocus?.unfocus();
                      if (byColour) _byColour[m.id] = {for (final x in game.chipSet) x.colour: 0};
                      save(0, breakdown: byColour ? _byColour[m.id] : null);
                    },
                  ),
                ),
              ],
            ),
            const SizedBox(height: 10),
            if (byColour)
              ..._steppers(context, game, m, name, counted, save)
            else
              KeyedSubtree(
                key: ValueKey('count-${m.id}'),
                child: TextField(
                  controller: _field(counted, m.id),
                  focusNode: _focus.putIfAbsent(m.id, FocusNode.new),
                  keyboardType: TextInputType.number,
                  inputFormatters: [TextInputFormatter.withFunction((old, next) => _typeable(next.text) ? next : old)],
                  // The number pad has no return key: a tap anywhere else
                  // puts it away, or it sits over the rest of the table.
                  onTapOutside: putKeyboardAway,
                  style: excon(26, tracking: -.02, color: c.ink),
                  cursorColor: c.ink,
                  decoration: InputDecoration.collapsed(
                    hintText: 'Stack worth ₹',
                    hintStyle: excon(26, tracking: -.02, color: c.ink3.withValues(alpha: .55)),
                  ),
                  onChanged: (typed) {
                    final rupees = _rupees(typed);
                    if (rupees == null) {
                      store.clearCount(group, game, m.id);
                    } else {
                      save(rupees);
                    }
                  },
                ),
              ),
          ],
        ),
      ),
    );
  }

  /// "Red · 100" with a − and a + for each colour, and the total under them.
  /// Colour is said in words: there is none anywhere else in this design.
  List<Widget> _steppers(
    BuildContext context,
    PokerGame game,
    Member m,
    String name,
    PokerCashOut? counted,
    void Function(int chips, {Map<String, int>? breakdown}) save,
  ) {
    final c = context.c;
    // Every tap is saved, so the store always has what this screen last
    // said; what it has now may be newer, from another phone.
    final counts = _byColour[m.id] = {
      for (final x in game.chipSet) x.colour: counted?.breakdown?[x.colour] ?? 0,
    };
    final total = game.chipSet.fold(0, (s, x) => s + (counts[x.colour] ?? 0) * x.value);

    void move(String colour, int by) {
      final next = (counts[colour] ?? 0) + by;
      if (next < 0 || total + by * game.chipSet.firstWhere((c) => c.colour == colour).value > kMaxAmount) return;
      setState(() => counts[colour] = next);
      save(game.chipSet.fold(0, (s, x) => s + (counts[x.colour] ?? 0) * x.value), breakdown: Map.of(counts));
    }

    return [
      for (final chip in game.chipSet)
        Padding(
          padding: const EdgeInsets.symmetric(vertical: 4),
          child: Row(
            children: [
              Expanded(
                child: Text('${colourName(chip.colour)} · ${inr(chip.value)}', style: ranade(14.5, color: c.ink2)),
              ),
              _Step(
                label: 'Fewer ${chip.colour} for $name',
                onTap: () => move(chip.colour, -1),
                child: Text('−', style: ranade(18, color: c.ink)),
              ),
              SizedBox(
                width: 44,
                child: Text('${counts[chip.colour] ?? 0}', textAlign: TextAlign.center, style: ranade(16, color: c.ink)),
              ),
              _Step(
                label: 'More ${chip.colour} for $name',
                onTap: () => move(chip.colour, 1),
                child: MullIcon(MullGlyph.plus, size: 15, color: c.ink, strokeWidth: 1.8),
              ),
            ],
          ),
        ),
      const SizedBox(height: 6),
      Text(inr(total), style: excon(26, tracking: -.02, color: c.ink)),
    ];
  }

  Widget _results(BuildContext context, Group group, PokerGame game) {
    final store = context.store;
    final c = context.c;
    final buyIns = group.buyInsFor(game.id);
    final cashOuts = group.cashOutsFor(game.id);
    final check = chipCheck(game, buyIns, cashOuts);
    final players = store.playersIn(group, game);
    final settled = check.balanced || _split;
    final result = settled
        ? settleGame(game, buyIns, cashOuts, seatOrder: [for (final m in group.members) m.id]..sort(), splitGap: _split)
        : null;

    return MullPage(
      glow: const GlowSpec(size: 440, top: -160, right: -150),
      header: DetailBar(label: '2 of 2', leading: BackButtonCircle(onTap: () => setState(() => _step = 0))),
      bottom: result == null
          ? null
          : PillButton(
              'Finish',
              onTap: () {
                store.finishGame(group, game, splitGap: _split);
                HapticFeedback.mediumImpact();
                Navigator.of(context).pop();
              },
            ),
      children: [
        PageTitle('Who pays whom', padding: const EdgeInsets.fromLTRB(Gutter.text, 22, Gutter.text, 0)),
        if (result == null)
          Surface(
            lift: Lift.focal,
            radius: 28,
            margin: const EdgeInsets.fromLTRB(Gutter.card, 30, Gutter.card, 0),
            padding: const EdgeInsets.fromLTRB(22, 20, 22, 22),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                Text(checkLine(check), style: MullType.cardTitle(c.ink, size: 18)),
                const SizedBox(height: 10),
                Text(
                  'Count again, or share the difference equally so nobody is singled out for it.',
                  style: MullType.body(c.ink3),
                ),
                const SizedBox(height: 20),
                InlineButton('Recount', height: 46, expand: true, filled: false, onTap: () => setState(() => _step = 0)),
                const SizedBox(height: 8),
                InlineButton('Split it between everyone', height: 46, expand: true, onTap: () => setState(() => _split = true)),
              ],
            ),
          )
        else ...[
          if (_split && !check.balanced)
            Footnote(
              gapLine(game, check.gapChips, players.length),
              padding: const EdgeInsets.fromLTRB(Gutter.text, 14, Gutter.text, 0),
            ),
          const Eyebrow('How it went', size: 10.5, tracking: .18, padding: EdgeInsets.fromLTRB(Gutter.text, 30, Gutter.text, 6)),
          for (final id in players)
            if (group.memberById(id) case final m?)
              Padding(
                padding: const EdgeInsets.fromLTRB(Gutter.text, 8, Gutter.text, 0),
                child: Row(
                  children: [
                    Expanded(child: Text(store.shortName(m), style: ranade(15.5, color: c.ink))),
                    Text(upDown(result.net[id] ?? 0), style: ranade(15.5, color: c.ink2)),
                  ],
                ),
              ),
          if (result.payments.isNotEmpty) ...[
            const Eyebrow('Payments', size: 10.5, tracking: .18, padding: EdgeInsets.fromLTRB(Gutter.text, 30, Gutter.text, 6)),
            for (final t in result.payments)
              Padding(
                padding: const EdgeInsets.fromLTRB(Gutter.text, 8, Gutter.text, 0),
                child: Text(paymentLine(store, group, t), style: ranade(15.5, color: c.ink)),
              ),
          ],
        ],
      ],
    );
  }
}

/// A − or + beside a chip colour.
///
/// Not a [CircleButton]: that one drops a second tap inside 350ms as a
/// double tap, and counting seven blue chips is seven quick taps.
class _Step extends StatelessWidget {
  const _Step({required this.label, required this.onTap, required this.child});

  final String label;
  final VoidCallback onTap;
  final Widget child;

  @override
  Widget build(BuildContext context) => Semantics(
    container: true,
    button: true,
    label: label,
    excludeSemantics: true,
    onTap: onTap,
    child: GestureDetector(
      behavior: HitTestBehavior.opaque,
      onTap: () {
        HapticFeedback.selectionClick();
        onTap();
      },
      child: Container(
        width: 44,
        height: 44,
        alignment: Alignment.center,
        decoration: surfaceOf(context.c, Lift.card, radius: BorderRadius.circular(22)),
        child: child,
      ),
    ),
  );
}

/// Cashes one player out mid-game: count their stack now.
Future<void> showCountOne(BuildContext context, Group group, PokerGame game, Member m) => showMullSheet<void>(
  context,
  fitContent: true,
  builder: (_) => _CountOneSheet(group: group, game: game, member: m),
);

/// Owns its field, so the field lives exactly as long as the sheet does,
/// closing animation included.
class _CountOneSheet extends StatefulWidget {
  const _CountOneSheet({required this.group, required this.game, required this.member});

  final Group group;
  final PokerGame game;
  final Member member;

  @override
  State<_CountOneSheet> createState() => _CountOneSheetState();
}

class _CountOneSheetState extends State<_CountOneSheet> {
  final _field = TextEditingController();

  @override
  void dispose() {
    _field.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    final store = context.store;
    return Padding(
      padding: const EdgeInsets.only(bottom: 24),
      child: Column(
        mainAxisSize: MainAxisSize.min,
        crossAxisAlignment: CrossAxisAlignment.stretch,
        children: [
          SheetHeader('Cash out ${store.shortName(widget.member)}'),
          Padding(
            padding: const EdgeInsets.fromLTRB(30, 12, 30, 24),
            child: BigField(controller: _field, numeric: true, hint: 'Stack worth ₹', autofocus: true),
          ),
          Padding(
            padding: const EdgeInsets.symmetric(horizontal: 24),
            child: PillButton(
              'Save',
              onTap: () {
                final chips = _rupees(_field.text);
                if (chips == null) {
                  Toast.show(context, 'Enter a whole stack between 0 and ${inr(kMaxAmount)}.');
                  return;
                }
                store.countStack(widget.group, widget.game, widget.member.id, chips);
                Navigator.of(context).pop();
              },
            ),
          ),
        ],
      ),
    );
  }
}
