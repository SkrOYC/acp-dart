import 'dart:convert';

import 'schema.dart';

/// The client's decision on a form or URL elicitation.
///
/// [CreateElicitationResponse.accept] can carry form values or report consent to open a URL. Unknown actions and their fields are preserved.
class CreateElicitationResponse {
  /// The wire action `accept`, `decline`, `cancel`, or an extension action.
  final String action;
  final Map<String, dynamic> _wire;

  CreateElicitationResponse.fromJson(Map<String, dynamic> json)
    : action = _requiredString(json, 'action'),
      _wire = _copyObject(json) {
    if (action == 'accept') _validateAcceptedContent(_wire['content']);
  }

  /// Records form submission or consent to open a URL.
  ///
  /// For a form, [content] maps property names to strings, booleans, finite numbers, or lists of strings. Values should conform to the requested schema. Unsupported values throw [FormatException]. For a URL, omit [content]. [CompleteElicitationNotification] reports completion separately.
  CreateElicitationResponse.accept({
    Map<String, Object?>? content,
    Map<String, dynamic>? meta,
  }) : action = 'accept',
       _wire = {'action': 'accept', 'content': ?content, '_meta': ?meta} {
    _validateAcceptedContent(_wire['content']);
  }

  /// Records that the user explicitly rejected the elicitation.
  CreateElicitationResponse.decline({Map<String, dynamic>? meta})
    : action = 'decline',
      _wire = {'action': 'decline', '_meta': ?meta};

  /// Records that the user dismissed the elicitation without choosing.
  CreateElicitationResponse.cancel({Map<String, dynamic>? meta})
    : action = 'cancel',
      _wire = {'action': 'cancel', '_meta': ?meta};

  /// Creates a response for an extension action. Throws [ArgumentError] if [action] is a standard action or [fields] contains an `action` key.
  CreateElicitationResponse.custom({
    required this.action,
    required Map<String, dynamic> fields,
  }) : _wire = _customActionWire(action, fields) {
    if (action == 'accept' || action == 'decline' || action == 'cancel') {
      throw ArgumentError.value(action, 'action', 'Must be a custom action');
    }
  }

  Map<String, dynamic> toJson() => _copyObject(_wire);

  Map<String, dynamic>? get meta => _optionalObject(_wire['_meta']);

  /// Submitted values keyed by form property name. A `null` value means the response carries no content. Only an `accept` action makes this field meaningful.
  Map<String, dynamic>? get content => _optionalObject(_wire['content']);
}

/// Compatibility name for early v1.5 model users.
typedef ElicitationResponseV15 = CreateElicitationResponse;

/// Agent notification that a URL interaction has finished.
///
/// The agent sends it to the client that received the original `elicitation/create` request. The client ignores unknown or already completed IDs.
class CompleteElicitationNotification {
  /// Opaque ID from the original URL-mode elicitation request on this connection.
  final String elicitationId;
  final Map<String, dynamic>? meta;

  CompleteElicitationNotification.fromJson(Map<String, dynamic> json)
    : elicitationId = _requiredString(json, 'elicitationId'),
      meta = _optionalObject(json['_meta']);

  const CompleteElicitationNotification({
    this.meta,
    required this.elicitationId,
  });

  Map<String, dynamic> toJson() => {
    'elicitationId': elicitationId,
    if (meta != null) '_meta': meta,
  };
}

typedef CompleteElicitationNotificationV15 = CompleteElicitationNotification;

/// Restricted JSON Schema definition for one form field.
///
/// String fields can declare single-select choices with `enum` or `oneOf`. Multi-select fields use an array of selected string values.
abstract class ElicitationPropertySchema {
  const ElicitationPropertySchema();
  Map<String, dynamic> toJson();
}

/// JSON Schema formats for string fields. [StringFormat.dateTime] serializes as `date-time`.
enum StringFormat { email, uri, date, dateTime }

/// Choice with a human-readable label and a stable value returned in the form response.
class EnumOption {
  /// Submitted string value for this choice. Serialized under the JSON Schema `const` key.
  final String constValue;
  final String title;
  final String? description;
  final Map<String, dynamic>? meta;

  const EnumOption({
    required this.constValue,
    required this.title,
    this.description,
    this.meta,
  });

  Map<String, dynamic> toJson() => {
    'const': constValue,
    'title': title,
    if (description != null) 'description': description,
    if (meta != null) '_meta': meta,
  };
}

/// String input or single-selection field. [enumValues] supplies plain choices and [oneOf] supplies choices with display labels.
class StringPropertySchema extends ElicitationPropertySchema {
  final String? title;
  final String? description;

  /// Minimum accepted string length as an unsigned 32-bit integer. Omit for no minimum.
  final num? minLength;

  /// Maximum accepted string length as an unsigned 32-bit integer. Omit for no maximum.
  final num? maxLength;

  /// Regular expression the submitted string must match. Omit to leave the pattern unconstrained.
  final String? pattern;

  /// Semantic format of the submitted string, such as a URI or date-time.
  final StringFormat? format;
  final String? defaultValue;

  /// Allowed values for a single select without separate display labels. Serialized as `enum`.
  final List<String>? enumValues;

  /// Single-select options with display labels. The response returns the selected [EnumOption.constValue].
  final List<EnumOption>? oneOf;
  final Map<String, dynamic>? meta;

  const StringPropertySchema({
    this.title,
    this.description,
    this.minLength,
    this.maxLength,
    this.pattern,
    this.format,
    this.defaultValue,
    this.enumValues,
    this.oneOf,
    this.meta,
  });

  @override
  Map<String, dynamic> toJson() => {
    'type': 'string',
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (minLength != null) 'minLength': minLength,
    if (maxLength != null) 'maxLength': maxLength,
    if (pattern != null) 'pattern': pattern,
    if (format != null) 'format': _stringFormat(format!),
    if (defaultValue != null) 'default': defaultValue,
    if (enumValues != null) 'enum': enumValues,
    if (oneOf != null)
      'oneOf': oneOf!.map((option) => option.toJson()).toList(),
    if (meta != null) '_meta': meta,
  };
}

/// Numeric form field. Values can have a fractional part and must be finite.
class NumberPropertySchema extends ElicitationPropertySchema {
  final String? title;
  final String? description;

  /// Inclusive lower bound. Omit for no lower bound.
  final num? minimum;

  /// Inclusive upper bound. Omit for no upper bound.
  final num? maximum;
  final num? defaultValue;
  final Map<String, dynamic>? meta;

  const NumberPropertySchema({
    this.title,
    this.description,
    this.minimum,
    this.maximum,
    this.defaultValue,
    this.meta,
  });

  @override
  Map<String, dynamic> toJson() => {
    'type': 'number',
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (minimum != null) 'minimum': minimum,
    if (maximum != null) 'maximum': maximum,
    if (defaultValue != null) 'default': defaultValue,
    if (meta != null) '_meta': meta,
  };
}

/// Whole-number form field. Bounds and the default must be representable as signed 64-bit integers.
class IntegerPropertySchema extends ElicitationPropertySchema {
  final String? title;
  final String? description;

  /// Inclusive signed 64-bit lower bound. Omit for no lower bound.
  final num? minimum;

  /// Inclusive signed 64-bit upper bound. Omit for no upper bound.
  final num? maximum;

  /// Suggested initial value as a signed 64-bit integer. Omit to leave it unspecified.
  final num? defaultValue;
  final Map<String, dynamic>? meta;

  const IntegerPropertySchema({
    this.title,
    this.description,
    this.minimum,
    this.maximum,
    this.defaultValue,
    this.meta,
  });

  @override
  Map<String, dynamic> toJson() => {
    'type': 'integer',
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (minimum != null) 'minimum': minimum,
    if (maximum != null) 'maximum': maximum,
    if (defaultValue != null) 'default': defaultValue,
    if (meta != null) '_meta': meta,
  };
}

/// Form field with boolean responses. An omitted [defaultValue] leaves the initial value unspecified.
class BooleanPropertySchema extends ElicitationPropertySchema {
  final String? title;
  final String? description;
  final bool? defaultValue;
  final Map<String, dynamic>? meta;

  const BooleanPropertySchema({
    this.title,
    this.description,
    this.defaultValue,
    this.meta,
  });

  @override
  Map<String, dynamic> toJson() => {
    'type': 'boolean',
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (defaultValue != null) 'default': defaultValue,
    if (meta != null) '_meta': meta,
  };
}

/// Allowed choices for a multi-select field. Plain and labelled choices both submit their string values.
abstract class MultiSelectItems {
  const MultiSelectItems();
  Map<String, dynamic> toJson();
}

/// Plain string choices encoded as `items: {"type": "string", "enum": [...]}` in the containing property.
class StringMultiSelectItems extends MultiSelectItems {
  final List<String> enumValues;
  final Map<String, dynamic>? meta;

  const StringMultiSelectItems({required this.enumValues, this.meta});

  @override
  Map<String, dynamic> toJson() => {
    'type': 'string',
    'enum': enumValues,
    if (meta != null) '_meta': meta,
  };
}

/// Labelled choices encoded as `items: {"anyOf": [...]}` in the containing property.
class TitledMultiSelectItems extends MultiSelectItems {
  final List<EnumOption> anyOf;
  final Map<String, dynamic>? meta;

  const TitledMultiSelectItems({required this.anyOf, this.meta});

  @override
  Map<String, dynamic> toJson() => {
    'anyOf': anyOf.map((option) => option.toJson()).toList(),
    if (meta != null) '_meta': meta,
  };
}

/// An extension item schema with its discriminator and additional wire fields.
class CustomMultiSelectItems extends MultiSelectItems {
  final String type;
  final Map<String, dynamic> fields;

  /// Creates an item schema of [type]. Throws [ArgumentError] if [fields] includes a `type` key.
  CustomMultiSelectItems({required this.type, this.fields = const {}}) {
    if (fields.containsKey('type')) {
      throw ArgumentError.value(fields, 'fields', 'Must not override type');
    }
  }

  @override
  Map<String, dynamic> toJson() => {'type': type, ...fields};
}

/// Selection field encoded as a JSON Schema array. A submitted value is a list of the selected strings.
class MultiSelectPropertySchema extends ElicitationPropertySchema {
  final String? title;
  final String? description;

  /// Minimum number of selections as an unsigned 64-bit integer. Omit for no minimum.
  final num? minItems;

  /// Maximum number of selections as an unsigned 64-bit integer. Omit for no maximum.
  final num? maxItems;

  /// The allowed values and their optional display labels. Use [StringMultiSelectItems] for plain values or [TitledMultiSelectItems] for labelled choices.
  final MultiSelectItems items;

  /// Values selected initially, using the submitted strings from [items]. An empty list selects nothing.
  final List<String>? defaultValues;
  final Map<String, dynamic>? meta;

  const MultiSelectPropertySchema({
    this.title,
    this.description,
    this.minItems,
    this.maxItems,
    required this.items,
    this.defaultValues,
    this.meta,
  });

  @override
  Map<String, dynamic> toJson() => {
    'type': 'array',
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (minItems != null) 'minItems': minItems,
    if (maxItems != null) 'maxItems': maxItems,
    'items': items.toJson(),
    if (defaultValues != null) 'default': defaultValues,
    if (meta != null) '_meta': meta,
  };
}

/// Extension form field with a custom JSON Schema `type` and additional wire fields.
class CustomElicitationPropertySchema extends ElicitationPropertySchema {
  final String type;
  final Map<String, dynamic> fields;

  /// Creates an extension field of [type]. Throws [ArgumentError] if [fields] includes a `type` key.
  CustomElicitationPropertySchema({
    required this.type,
    this.fields = const {},
  }) {
    if (fields.containsKey('type')) {
      throw ArgumentError.value(fields, 'fields', 'Must not override type');
    }
  }

  @override
  Map<String, dynamic> toJson() => {'type': type, ...fields};
}

/// Extensible v1.5 session update payload preservation helper.
class SessionUpdateV15 {
  final String sessionUpdate;
  final Map<String, dynamic> _wire;

  SessionUpdateV15.fromJson(Map<String, dynamic> json)
    : sessionUpdate = _requiredString(json, 'sessionUpdate'),
      _wire = _copyObject(json);

  Map<String, dynamic> toJson() => _copyObject(_wire);
}

/// Live advisory for the user. An agent sends it only when the client advertises [ClientSessionCapabilities.notices]. Delivery and display are best effort, and the notice does not belong to session history.
class NoticeSessionUpdateV15 extends SessionUpdate {
  /// Presentation hint. Standard severities are `info`, `warning`, and `error`. Other strings can represent extension severities.
  final String severity;

  /// Required nonempty plain-text message that stands alone without [description].
  final String title;

  /// Optional plain-text detail or guidance. A `null` value omits it.
  final String? description;
  final Map<String, dynamic>? meta;

  /// Creates a live notice. Supply a nonempty plain-text [title] even when [description] is provided.
  NoticeSessionUpdateV15({
    required this.severity,
    required this.title,
    this.description,
    this.meta,
  });

  factory NoticeSessionUpdateV15.fromJson(Map<String, dynamic> json) {
    if (json['sessionUpdate'] != 'notice') {
      throw FormatException('Expected sessionUpdate to be "notice"');
    }
    final title = _requiredString(json, 'title');
    if (title.isEmpty) {
      throw FormatException('Expected a non-empty notice title');
    }
    final description = json['description'];
    final meta = json['_meta'];
    return NoticeSessionUpdateV15(
      severity: _requiredString(json, 'severity'),
      title: title,
      description: description is String ? description : null,
      meta: meta is Map ? Map<String, dynamic>.from(meta) : null,
    );
  }

  Map<String, dynamic> toJson() => {
    'sessionUpdate': 'notice',
    'severity': severity,
    'title': title,
    if (description != null) 'description': description,
    if (meta != null) '_meta': meta,
  };
}

String _stringFormat(StringFormat format) => switch (format) {
  StringFormat.email => 'email',
  StringFormat.uri => 'uri',
  StringFormat.date => 'date',
  StringFormat.dateTime => 'date-time',
};

Map<String, dynamic> _customActionWire(
  String action,
  Map<String, dynamic> fields,
) {
  if (fields.containsKey('action')) {
    throw ArgumentError.value(fields, 'fields', 'Must not override action');
  }
  return {'action': action, ...fields};
}

String _requiredString(Map<String, dynamic> json, String key) {
  final value = json[key];
  if (value is! String) {
    throw FormatException('Expected "$key" to be a string');
  }
  return value;
}

void _validateAcceptedContent(Object? content) {
  if (content == null) return;
  if (content is! Map) {
    throw FormatException('Expected accepted content to be an object or null');
  }
  for (final entry in content.entries) {
    final value = entry.value;
    final valid =
        value is String ||
        value is bool ||
        (value is num && value.isFinite) ||
        (value is List && value.every((item) => item is String));
    if (entry.key is! String || !valid) {
      throw FormatException('Invalid elicitation content value');
    }
  }
}

Map<String, dynamic> _copyObject(Map<String, dynamic> value) =>
    Map<String, dynamic>.from(jsonDecode(jsonEncode(value)) as Map);

Map<String, dynamic>? _optionalObject(Object? value) {
  if (value == null) return null;
  if (value is! Map) throw FormatException('Expected an object or null');
  return Map<String, dynamic>.from(value);
}
