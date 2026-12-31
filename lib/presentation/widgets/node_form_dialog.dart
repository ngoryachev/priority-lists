import 'package:flutter/material.dart';

import '../../domain/models/color_preset.dart';
import '../../domain/models/priority.dart';
import '../../domain/models/priority_node.dart';
import 'color_picker_dialog.dart';
import 'priority_picker_widget.dart';

class NodeFormResult {
  final String title;
  final String description;
  final Priority priority;
  final ColorPreset? colorPreset;

  NodeFormResult({
    required this.title,
    required this.description,
    required this.priority,
    required this.colorPreset,
  });
}

/// Create/edit form for any node in the tree — the same dialog whether the node
/// sits at the top level or ten levels down.
class NodeFormDialog extends StatefulWidget {
  final String? initialTitle;
  final String? initialDescription;
  final Priority initialPriority;
  final ColorPreset? initialColor;

  /// Name of the node the new child goes under, shown in the header so it is
  /// obvious which level is being added to. Null for the top level.
  final String? parentTitle;

  /// Whether the priority picker is part of the form.
  ///
  /// Off for a role: a role's priority is what makes it the active one, so
  /// editing its title here must not switch roles (or leave the roles with no
  /// active one at all). Switching is the chip tap's job. [initialPriority]
  /// then comes back unchanged.
  final bool showPriority;

  /// The lowest priority the form may return. Picker segments below it are
  /// disabled, and the result is clamped to it. Null means every priority is
  /// allowed.
  final Priority? lowestAllowedPriority;

  const NodeFormDialog({
    super.key,
    this.initialTitle,
    this.initialDescription,
    this.initialPriority = Priority.low,
    this.initialColor,
    this.parentTitle,
    this.showPriority = true,
    this.lowestAllowedPriority,
  });

  @override
  State<NodeFormDialog> createState() => _NodeFormDialogState();
}

class _NodeFormDialogState extends State<NodeFormDialog> {
  late final TextEditingController _titleController;
  late final TextEditingController _descriptionController;
  late Priority _selectedPriority;
  ColorPreset? _selectedColor;
  final _formKey = GlobalKey<FormState>();

  /// The description starts as a one-row placeholder so that on a phone the
  /// priority picker below it stays on screen. One tap opens the full field;
  /// it does not collapse again.
  bool _descriptionExpanded = false;
  final FocusNode _descriptionFocus = FocusNode();

  @override
  void initState() {
    super.initState();
    _titleController = TextEditingController(text: widget.initialTitle ?? '');
    _descriptionController =
        TextEditingController(text: widget.initialDescription ?? '');
    _selectedPriority = widget.initialPriority;
    _selectedColor = widget.initialColor;
  }

  @override
  void dispose() {
    _titleController.dispose();
    _descriptionController.dispose();
    _descriptionFocus.dispose();
    super.dispose();
  }

  bool get _isEditing => widget.initialTitle != null;

  String get _dialogTitle {
    if (_isEditing) return 'Edit';
    final parent = widget.parentTitle;
    // The top level is the roles, so a node created without a parent is one.
    return parent == null ? 'New Role' : 'New Node in "$parent"';
  }

  @override
  Widget build(BuildContext context) {
    return AlertDialog(
      title: Text(_dialogTitle),
      content: Form(
        key: _formKey,
        child: SingleChildScrollView(
          child: Column(
            mainAxisSize: MainAxisSize.min,
            crossAxisAlignment: CrossAxisAlignment.stretch,
            children: [
              TextFormField(
                controller: _titleController,
                decoration: const InputDecoration(
                  labelText: 'Title',
                  border: OutlineInputBorder(),
                ),
                maxLength: PriorityNode.maxTitleLength,
                autofocus: true,
                validator: (value) {
                  if (value == null || value.trim().isEmpty) {
                    return 'Title is required';
                  }
                  return null;
                },
              ),
              const SizedBox(height: 4),
              _buildDescription(context),
              if (widget.showPriority) ...[
                const SizedBox(height: 16),
                const Text('Priority'),
                const SizedBox(height: 8),
                PriorityPickerWidget(
                  selected: _selectedPriority,
                  lowestAllowed: widget.lowestAllowedPriority,
                  onChanged: (p) => setState(() => _selectedPriority = p),
                ),
              ],
              const SizedBox(height: 16),
              InkWell(
                onTap: _pickColor,
                child: Row(
                  children: [
                    Container(
                      width: 40,
                      height: 40,
                      decoration: BoxDecoration(
                        color: _selectedColor == null
                            ? null
                            : Color(_selectedColor!.colorValue),
                        borderRadius: BorderRadius.circular(8),
                        border: Border.all(color: Colors.grey.shade400),
                      ),
                      child: _selectedColor == null
                          ? Icon(Icons.block, size: 18, color: Colors.grey.shade500)
                          : null,
                    ),
                    const SizedBox(width: 12),
                    Text(
                      _selectedColor?.label ?? 'No colour',
                      style: Theme.of(context).textTheme.bodyLarge,
                    ),
                    const Spacer(),
                    const Icon(Icons.chevron_right),
                  ],
                ),
              ),
            ],
          ),
        ),
      ),
      actions: [
        TextButton(
          onPressed: () => Navigator.of(context).pop(),
          child: const Text('Cancel'),
        ),
        FilledButton(
          onPressed: _submit,
          child: Text(_isEditing ? 'Save' : 'Create'),
        ),
      ],
    );
  }

  Widget _buildDescription(BuildContext context) {
    if (_descriptionExpanded) {
      return TextFormField(
        key: const Key('description-field'),
        controller: _descriptionController,
        focusNode: _descriptionFocus,
        decoration: const InputDecoration(
          labelText: 'Description (optional)',
          border: OutlineInputBorder(),
        ),
        maxLines: 3,
      );
    }

    final theme = Theme.of(context);
    final initial = (widget.initialDescription ?? '').trim();
    final hasDescription = initial.isNotEmpty;
    final label = hasDescription
        ? initial.split('\n').first.trim()
        : 'Add description';
    return InkWell(
      key: const Key('description-collapsed'),
      onTap: _expandDescription,
      borderRadius: BorderRadius.circular(4),
      child: Padding(
        padding: const EdgeInsets.symmetric(vertical: 12),
        child: Row(
          children: [
            Icon(Icons.notes, color: theme.colorScheme.onSurfaceVariant),
            const SizedBox(width: 12),
            Expanded(
              child: Text(
                label,
                maxLines: 1,
                overflow: TextOverflow.ellipsis,
                style: hasDescription
                    ? theme.textTheme.bodyLarge
                    : theme.textTheme.bodyLarge?.copyWith(
                        color: theme.colorScheme.onSurfaceVariant,
                      ),
              ),
            ),
          ],
        ),
      ),
    );
  }

  void _expandDescription() {
    setState(() => _descriptionExpanded = true);
    WidgetsBinding.instance.addPostFrameCallback((_) {
      if (mounted) _descriptionFocus.requestFocus();
    });
  }

  Future<void> _pickColor() async {
    final choice = await ColorPickerDialog.show(context, selected: _selectedColor);
    if (choice != null) {
      setState(() => _selectedColor = choice.preset);
    }
  }

  void _submit() {
    if (!_formKey.currentState!.validate()) return;
    final floor = widget.lowestAllowedPriority;
    final priority = floor != null && _selectedPriority.value > floor.value
        ? floor
        : _selectedPriority;
    Navigator.of(context).pop(
      NodeFormResult(
        title: _titleController.text.trim(),
        description: _descriptionController.text.trim(),
        priority: priority,
        colorPreset: _selectedColor,
      ),
    );
  }
}
