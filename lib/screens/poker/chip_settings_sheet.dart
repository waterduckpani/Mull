import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';

/// "₹500 buy-in", or with chips, "₹500 buy-in · 3 chip colours".
String chipSummary(PokerSettings s) => [
  '${inr(s.buyIn)} buy-in',
  if (s.chips.isNotEmpty) '${s.chips.length} chip ${s.chips.length == 1 ? 'colour' : 'colours'}',
].join(' · ');

String colourName(String key) => '${key[0].toUpperCase()}${key.substring(1)}';

/// Puts the keyboard away. The number pad has no return key, so a tap
/// anywhere outside the field is the only way out of it.
void putKeyboardAway(PointerDownEvent _) => FocusManager.instance.primaryFocus?.unfocus();

/// A poker group's defaults: the buy-in, and what each chip colour is worth.
/// Saved as typed, and used by games started afterwards. An admin's to set.
Future<void> showChipSettings(BuildContext context, Group group) =>
    showMullSheet<void>(context, height: 700, builder: (_) => _ChipSettings(group: group));

class _ChipSettings extends StatefulWidget {
  const _ChipSettings({required this.group});

  final Group group;

  @override
  State<_ChipSettings> createState() => _ChipSettingsState();
}

class _ChipSettingsState extends State<_ChipSettings> {
  PokerSettings get _s => widget.group.poker!;
  late final _buyIn = AmountController(_s.buyIn);

  @override
  void dispose() {
    _buyIn.dispose();
    super.dispose();
  }

  void _save() {
    context.readStore.updateGroup(widget.group);
    setState(() {});
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHeader('Buy-in and chips'),
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            keyboardDismissBehavior: ScrollViewKeyboardDismissBehavior.onDrag,
            padding: const EdgeInsets.fromLTRB(30, 12, 30, 30),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                BigField(
                  controller: _buyIn,
                  numeric: true,
                  hint: '₹500',
                  trailing: Text('buy-in', style: ranade(11.5, color: c.ink3)),
                  onChanged: (_) {
                    final amount = _buyIn.amount;
                    if (amount != null && amount > 0) {
                      _s
                        ..buyIn = amount
                        ..chipsPerBuyIn = amount;
                      _save();
                    }
                  },
                  help: const Text('Changes apply to the next game, never one already going.'),
                ),
                const SizedBox(height: 30),
                ChipValues(
                  chips: _s.chips,
                  onChanged: (chips) {
                    _s.chips = chips;
                    _save();
                  },
                ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

/// What each chip colour is worth, in rupees. Optional: without it, stacks
/// are counted as one total each.
///
/// Real chips carry face values, red ₹10, black ₹100, and a stack is worth
/// what its chips add up to. Naming the colours here lets the count go chip
/// by chip and Mull do the adding.
class ChipValues extends StatefulWidget {
  const ChipValues({super.key, required this.chips, required this.onChanged});

  final List<ChipColour> chips;
  final ValueChanged<List<ChipColour>> onChanged;

  @override
  State<ChipValues> createState() => _ChipValuesState();
}

class _ChipValuesState extends State<ChipValues> {
  final _values = <String, TextEditingController>{};
  bool _adding = false;

  @override
  void dispose() {
    for (final v in _values.values) {
      v.dispose();
    }
    super.dispose();
  }

  void _set(String colour, String typed) {
    final value = int.tryParse(typed.replaceAll(RegExp(r'[^0-9]'), '')) ?? 0;
    widget.onChanged([for (final x in widget.chips) x.colour == colour ? ChipColour(colour, value) : x]);
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final unused = [for (final k in kChipColours) if (!widget.chips.any((x) => x.colour == k)) k];
    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const Eyebrow('Chip values', size: 10.5, tracking: .18),
        const SizedBox(height: 8),
        Text(
          widget.chips.isEmpty
              ? 'Optional. Say what each colour is worth and stacks are counted chip by chip. '
                    'Without it, each stack is counted as one total in rupees.'
              : 'Stacks are counted chip by chip. A colour worth nothing yet is left out.',
          style: MullType.caption(c.ink3),
        ),
        const SizedBox(height: 10),
        for (final chip in widget.chips)
          Padding(
            padding: const EdgeInsets.symmetric(vertical: 4),
            child: Row(
              children: [
                Expanded(child: Text(colourName(chip.colour), style: ranade(16, color: c.ink))),
                Text('₹', style: ranade(16, color: c.ink3)),
                const SizedBox(width: 4),
                SizedBox(
                  width: 80,
                  child: TextField(
                    key: ValueKey('chip-${chip.colour}'),
                    controller: _values.putIfAbsent(
                      chip.colour,
                      () => TextEditingController(text: chip.value == 0 ? '' : '${chip.value}'),
                    ),
                    keyboardType: TextInputType.number,
                    inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                    onTapOutside: putKeyboardAway,
                    style: ranade(16, color: c.ink),
                    cursorColor: c.ink,
                    decoration: InputDecoration.collapsed(
                      hintText: 'worth',
                      hintStyle: ranade(16, color: c.ink3.withValues(alpha: .55)),
                    ),
                    onChanged: (typed) => _set(chip.colour, typed),
                  ),
                ),
                Pressable(
                  onTap: () {
                    _values.remove(chip.colour)?.dispose();
                    widget.onChanged([for (final x in widget.chips) if (x.colour != chip.colour) x]);
                  },
                  semanticLabel: 'Remove ${chip.colour}',
                  child: Padding(
                    padding: const EdgeInsets.fromLTRB(12, 10, 0, 10),
                    child: Text('Remove', style: ranade(13, color: c.ink3)),
                  ),
                ),
              ],
            ),
          ),
        if (unused.isNotEmpty && !_adding)
          Pressable(
            onTap: () => setState(() => _adding = true),
            scale: .98,
            child: Padding(
              padding: const EdgeInsets.symmetric(vertical: 12),
              child: Text('Add a chip colour', style: ranade(15, color: c.ink2)),
            ),
          ),
        if (_adding)
          Padding(
            padding: const EdgeInsets.only(top: 8),
            child: Wrap(
              spacing: 8,
              runSpacing: 8,
              children: [
                for (final k in unused)
                  ChipButton(
                    colourName(k),
                    onTap: () {
                      setState(() => _adding = false);
                      widget.onChanged([...widget.chips, ChipColour(k, 0)]);
                    },
                  ),
              ],
            ),
          ),
      ],
    );
  }
}
