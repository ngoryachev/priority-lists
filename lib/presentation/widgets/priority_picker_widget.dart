import 'package:flutter/material.dart';

import '../../domain/models/priority.dart';

class PriorityPickerWidget extends StatelessWidget {
  final Priority selected;
  final ValueChanged<Priority> onChanged;

  /// The lowest priority that may be picked. Segments below it are disabled.
  /// Null means every priority is allowed.
  final Priority? lowestAllowed;

  const PriorityPickerWidget({
    super.key,
    required this.selected,
    required this.onChanged,
    this.lowestAllowed,
  });

  @override
  Widget build(BuildContext context) {
    return SegmentedButton<Priority>(
      segments: Priority.values.map((p) {
        return ButtonSegment<Priority>(
          value: p,
          label: Text(p.label),
          enabled: lowestAllowed == null || p.value <= lowestAllowed!.value,
        );
      }).toList(),
      selected: {selected},
      onSelectionChanged: (selection) => onChanged(selection.first),
    );
  }
}
