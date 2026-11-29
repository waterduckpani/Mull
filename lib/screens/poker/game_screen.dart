import 'package:flutter/widgets.dart';

/// One game: live, it is the table; finished, it is the result. Built in Task 8.
class GameScreen extends StatelessWidget {
  const GameScreen({super.key, required this.groupId, required this.gameId});

  final String groupId;
  final String gameId;

  @override
  Widget build(BuildContext context) => const SizedBox.shrink();
}
