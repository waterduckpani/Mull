import 'package:flutter/material.dart';
import 'package:flutter/services.dart';

import '../../core/money.dart';
import '../../data/models.dart';
import '../../data/store.dart';
import '../../ui/sheet.dart';
import '../../ui/tokens.dart';
import '../../ui/widgets.dart';

/// "₹500 buys 500 chips", or with colours, "₹500 buys 500 chips · 3 colours".
String chipSummary(PokerSettings s) => [
  '${inr(s.buyIn)} buys ${s.chipsPerBuyIn} chips',
  if (s.chips.isNotEmpty) '${s.chips.length} ${s.chips.length == 1 ? 'colour' : 'colours'}',
].join(' · ');

/// A poker group's chips: what a buy-in costs and buys, and, if anyone wants
/// to count by colour, what each colour is worth. Saved as it is typed, and
/// only ever used by games started afterwards.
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
  late final _per = TextEditingController(text: '${_s.chipsPerBuyIn}');
  final _values = <String, TextEditingController>{};
  bool _adding = false;

  @override
  void dispose() {
    _buyIn.dispose();
    _per.dispose();
    for (final v in _values.values) {
      v.dispose();
    }
    super.dispose();
  }

  void _save() {
    context.readStore.updateGroup(widget.group);
    setState(() {});
  }

  void _setValue(String colour, String typed) {
    final value = int.tryParse(typed) ?? 0;
    _s.chips = [for (final c in _s.chips) c.colour == colour ? ChipColour(colour, value) : c];
    _save();
  }

  @override
  Widget build(BuildContext context) {
    final c = context.c;
    final unused = [for (final k in kChipColours) if (!_s.chips.any((x) => x.colour == k)) k];

    return Column(
      crossAxisAlignment: CrossAxisAlignment.stretch,
      children: [
        const SheetHeader('Chips'),
        Expanded(
          child: SingleChildScrollView(
            physics: const BouncingScrollPhysics(),
            padding: const EdgeInsets.fromLTRB(30, 12, 30, 30),
            child: Column(
              crossAxisAlignment: CrossAxisAlignment.stretch,
              children: [
                BigField(
                  controller: _buyIn,
                  numeric: true,
                  hint: '₹500',
                  trailing: Text('buys', style: ranade(11.5, color: c.ink3)),
                  onChanged: (_) {
                    if ((_buyIn.amount ?? 0) > 0) {
                      _s.buyIn = _buyIn.amount!;
                      _save();
                    }
                  },
                ),
                const SizedBox(height: 18),
                BigField(
                  controller: _per,
                  numeric: true,
                  hint: '500',
                  trailing: Text('chips', style: ranade(11.5, color: c.ink3)),
                  onChanged: (typed) {
                    final n = int.tryParse(typed.replaceAll(RegExp(r'[^0-9]'), ''));
                    if (n != null && n > 0) {
                      _s.chipsPerBuyIn = n;
                      _save();
                    }
                  },
                  help: const Text('Changes apply to the next game, never one already going.'),
                ),
                const SizedBox(height: 30),
                const Eyebrow('Colours', size: 10.5, tracking: .18),
                const SizedBox(height: 8),
                Text(
                  'Optional. Name your colours and stacks are counted chip by chip instead of as one total.',
                  style: MullType.caption(c.ink3),
                ),
                const SizedBox(height: 12),
                for (final chip in _s.chips)
                  Padding(
                    padding: const EdgeInsets.symmetric(vertical: 6),
                    child: Row(
                      children: [
                        Expanded(child: Text(_name(chip.colour), style: ranade(16, color: c.ink))),
                        SizedBox(
                          width: 90,
                          child: TextField(
                            key: ValueKey('chip-${chip.colour}'),
                            controller: _values.putIfAbsent(
                              chip.colour,
                              () => TextEditingController(text: chip.value == 0 ? '' : '${chip.value}'),
                            ),
                            keyboardType: TextInputType.number,
                            inputFormatters: [FilteringTextInputFormatter.digitsOnly, LengthLimitingTextInputFormatter(6)],
                            textAlign: TextAlign.end,
                            style: ranade(16, color: c.ink),
                            decoration: InputDecoration.collapsed(
                              hintText: 'worth',
                              hintStyle: ranade(16, color: c.ink3.withValues(alpha: .55)),
                            ),
                            onChanged: (typed) => _setValue(chip.colour, typed),
                          ),
                        ),
                        const SizedBox(width: 12),
                        Pressable(
                          onTap: () {
                            _s.chips = [for (final x in _s.chips) if (x.colour != chip.colour) x];
                            _values.remove(chip.colour)?.dispose();
                            _save();
                          },
                          semanticLabel: 'Remove ${chip.colour}',
                          child: Padding(
                            padding: const EdgeInsets.all(8),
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
                      padding: const EdgeInsets.symmetric(vertical: 14),
                      child: Text('Add a colour', style: ranade(15, color: c.ink2)),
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
                            _name(k),
                            onTap: () {
                              _s.chips = [..._s.chips, ChipColour(k, 0)];
                              _adding = false;
                              _save();
                            },
                          ),
                      ],
                    ),
                  ),
              ],
            ),
          ),
        ),
      ],
    );
  }
}

String _name(String key) => '${key[0].toUpperCase()}${key.substring(1)}';
