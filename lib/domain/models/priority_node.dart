import 'color_preset.dart';
import 'node_mark.dart';
import 'priority.dart';

/// A single node of the priority tree.
///
/// Root nodes ([parentId] == null) are what used to be "lists" and everything
/// below them what used to be "items" — but there is no type distinction any
/// more: every node carries a title, a description and a priority, and every
/// node can hold children at any depth.
class PriorityNode {
  static const int maxTitleLength = 200;

  final String id;

  /// Parent node, or null when this node sits at the top level.
  final String? parentId;

  final String title;
  final String description;
  final Priority priority;

  /// Manual rank among siblings. Sorting is (priority, position, createdAt):
  /// position only ever breaks ties inside one priority group, so raising a
  /// node's priority still moves it to the top of the level.
  final int position;

  /// Optional accent colour. Null means "inherit from the ancestor chain".
  final ColorPreset? colorPreset;

  /// Working state, orthogonal to [priority]: null for the usual case, 🔥 for
  /// "in progress" and 🧊 for "blocked / waiting". A marked node is lifted out
  /// of its level's card list and pinned above it.
  final NodeMark? mark;

  /// "Out of focus": only meaningful on a role (a top-level node). The role's
  /// chip is drawn muted, but the flag is orthogonal to [priority] — it never
  /// changes which role is active — and to [position]: the chip keeps its
  /// place in the row. Synced like every other field.
  final bool unfocused;

  final DateTime createdAt;
  final DateTime updatedAt;

  PriorityNode({
    required this.id,
    this.parentId,
    required this.title,
    this.description = '',
    required this.priority,
    this.position = 0,
    this.colorPreset,
    this.mark,
    this.unfocused = false,
    required this.createdAt,
    required this.updatedAt,
  }) {
    if (title.isEmpty) {
      throw ArgumentError('Node title must not be empty');
    }
    if (title.length > maxTitleLength) {
      throw ArgumentError(
        'Node title must not exceed $maxTitleLength characters',
      );
    }
    if (parentId == id) {
      throw ArgumentError('Node cannot be its own parent');
    }
  }

  bool get isRoot => parentId == null;

  /// [clearColorPreset] exists because [colorPreset] is nullable: passing null
  /// means "leave it alone", so dropping the colour needs its own flag.
  /// [clearMark] is the same thing for [mark].
  PriorityNode copyWith({
    String? title,
    String? description,
    Priority? priority,
    int? position,
    ColorPreset? colorPreset,
    bool clearColorPreset = false,
    NodeMark? mark,
    bool clearMark = false,
    bool? unfocused,
    DateTime? updatedAt,
  }) {
    return PriorityNode(
      id: id,
      parentId: parentId,
      title: title ?? this.title,
      description: description ?? this.description,
      priority: priority ?? this.priority,
      position: position ?? this.position,
      colorPreset: clearColorPreset ? null : (colorPreset ?? this.colorPreset),
      mark: clearMark ? null : (mark ?? this.mark),
      unfocused: unfocused ?? this.unfocused,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  /// Re-parents the node. Separate from [copyWith] because `null` is a
  /// meaningful destination here (the top level), which a nullable named
  /// parameter cannot express.
  PriorityNode withParent(String? newParentId, {DateTime? updatedAt}) {
    return PriorityNode(
      id: id,
      parentId: newParentId,
      title: title,
      description: description,
      priority: priority,
      position: position,
      colorPreset: colorPreset,
      mark: mark,
      unfocused: unfocused,
      createdAt: createdAt,
      updatedAt: updatedAt ?? this.updatedAt,
    );
  }

  @override
  bool operator ==(Object other) =>
      identical(this, other) || other is PriorityNode && id == other.id;

  @override
  int get hashCode => id.hashCode;
}
