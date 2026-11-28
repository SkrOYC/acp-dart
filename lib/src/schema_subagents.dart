part of 'schema.dart';

/// Advertises support for child sessions and inter-session messages.
@JsonSerializable()
class SubagentCapabilities {
  @JsonKey(name: '_meta', includeIfNull: false)
  final Map<String, dynamic>? meta;

  const SubagentCapabilities({this.meta});

  factory SubagentCapabilities.fromJson(Map<String, dynamic> json) =>
      _$SubagentCapabilitiesFromJson(_normalizeOptionalObjects(json, const []));

  Map<String, dynamic> toJson() => _$SubagentCapabilitiesToJson(this);
}

/// Actions that the client can initiate for a specific child session.
@JsonSerializable(explicitToJson: true)
class SubagentSessionCapabilities {
  @JsonKey(name: '_meta', includeIfNull: false)
  final Map<String, dynamic>? meta;

  @JsonKey(includeIfNull: false)
  final SessionCancelCapabilities? cancel;

  const SubagentSessionCapabilities({this.meta, this.cancel});

  factory SubagentSessionCapabilities.fromJson(Map<String, dynamic> json) =>
      _$SubagentSessionCapabilitiesFromJson(
        _normalizeOptionalObjects(json, ['cancel']),
      );

  Map<String, dynamic> toJson() => _$SubagentSessionCapabilitiesToJson(this);
}

/// Allows the client to cancel work in the child session.
@JsonSerializable()
class SessionCancelCapabilities {
  @JsonKey(name: '_meta', includeIfNull: false)
  final Map<String, dynamic>? meta;

  const SessionCancelCapabilities({this.meta});

  factory SessionCancelCapabilities.fromJson(Map<String, dynamic> json) =>
      _$SessionCancelCapabilitiesFromJson(
        _normalizeOptionalObjects(json, const []),
      );

  Map<String, dynamic> toJson() => _$SessionCancelCapabilitiesToJson(this);
}

/// A snapshot of a child session's foreground work.
sealed class StateUpdate {
  final Map<String, dynamic>? meta;

  const StateUpdate({this.meta});

  String get state;

  factory StateUpdate.fromJson(Map<String, dynamic> json) {
    final meta = _optionalWireObject(json['_meta']);
    return switch (json['state']) {
      'running' => RunningStateUpdate(meta: meta),
      'idle' => IdleStateUpdate.fromJson(json),
      'requires_action' => RequiresActionStateUpdate(meta: meta),
      'unknown' => UnknownStateUpdate(meta: meta),
      String state => CustomStateUpdate(state: state, fields: json),
      _ => throw const FormatException('Expected a state string'),
    };
  }

  Map<String, dynamic> toJson() => {
    'state': state,
    if (meta != null) '_meta': meta,
  };
}

class RunningStateUpdate extends StateUpdate {
  const RunningStateUpdate({super.meta});

  @override
  String get state => 'running';
}

class RequiresActionStateUpdate extends StateUpdate {
  const RequiresActionStateUpdate({super.meta});

  @override
  String get state => 'requires_action';
}

/// The agent can't determine the child's current foreground activity.
class UnknownStateUpdate extends StateUpdate {
  const UnknownStateUpdate({super.meta});

  @override
  String get state => 'unknown';
}

/// A state value defined by a future protocol version or an extension.
class CustomStateUpdate extends StateUpdate {
  @override
  final String state;
  final Map<String, dynamic> fields;

  CustomStateUpdate({required this.state, required Map<String, dynamic> fields})
    : fields = Map.unmodifiable(fields),
      super(meta: _optionalWireObject(fields['_meta']));

  @override
  Map<String, dynamic> toJson() => {...fields, 'state': state};
}

/// A child that is no longer running foreground work.
class IdleStateUpdate extends StateUpdate {
  final String? stopReason;
  final StateUpdateError? error;

  /// Extra wire fields for custom stop reasons.
  final Map<String, dynamic> customFields;

  const IdleStateUpdate({
    super.meta,
    this.stopReason,
    this.error,
    this.customFields = const {},
  });

  @override
  String get state => 'idle';

  factory IdleStateUpdate.fromJson(Map<String, dynamic> json) {
    final stopReason = _optionalString(json['stopReason']);
    const knownReasons = {
      'end_turn',
      'max_tokens',
      'max_turn_requests',
      'refusal',
      'cancelled',
      'error',
    };
    return IdleStateUpdate(
      meta: _optionalWireObject(json['_meta']),
      stopReason: stopReason,
      error: stopReason == 'error'
          ? StateUpdateError._fromOptionalJson(json['error'])
          : null,
      customFields: stopReason != null && !knownReasons.contains(stopReason)
          ? Map.unmodifiable(json)
          : const {},
    );
  }

  @override
  Map<String, dynamic> toJson() => {
    ...customFields,
    ...super.toJson(),
    if (stopReason != null) 'stopReason': stopReason,
    if (stopReason == 'error' && error != null) 'error': error?.toJson(),
  };
}

/// JSON-RPC error details for a child whose foreground work failed.
class StateUpdateError {
  final int code;
  final String message;
  final Object? data;

  const StateUpdateError({
    required this.code,
    required this.message,
    this.data,
  });

  static StateUpdateError? _fromOptionalJson(Object? value) {
    if (value is! Map) return null;
    final code = value['code'];
    final message = value['message'];
    if (code is! num ||
        code < -2147483648 ||
        code > 2147483647 ||
        code != code.truncateToDouble() ||
        message is! String) {
      return null;
    }
    return StateUpdateError(
      code: code.toInt(),
      message: message,
      data: value['data'],
    );
  }

  Map<String, dynamic> toJson() => {
    'code': code,
    'message': message,
    if (data != null) 'data': data,
  };
}

/// Creates or changes a child association in the enclosing parent session.
class SubagentUpdate extends SessionUpdate {
  static const _patchFields = {
    'title',
    'description',
    'capabilities',
    'state',
    'cwd',
    'additionalDirectories',
    '_meta',
  };

  final SessionId sessionId;
  final String? title;
  final String? description;
  final SubagentSessionCapabilities? capabilities;
  final StateUpdate? state;
  final String? cwd;
  final List<String>? additionalDirectories;
  final Map<String, dynamic>? meta;

  /// Wire keys to clear explicitly. Omitted keys leave previous values intact.
  final Set<String> clearedFields;

  SubagentUpdate({
    required this.sessionId,
    this.title,
    this.description,
    this.capabilities,
    this.state,
    this.cwd,
    this.additionalDirectories,
    this.meta,
    this.clearedFields = const {},
  });

  factory SubagentUpdate.fromJson(Map<String, dynamic> json) {
    final capabilities = _optionalWireObject(json['capabilities']);
    final state = _optionalWireObject(json['state']);
    return SubagentUpdate(
      sessionId: json['sessionId'] as String,
      title: _optionalString(json['title']),
      description: _optionalString(json['description']),
      capabilities: capabilities == null
          ? null
          : SubagentSessionCapabilities.fromJson(capabilities),
      state: state != null && state['state'] is String
          ? StateUpdate.fromJson(state)
          : null,
      cwd: json['cwd'] as String?,
      additionalDirectories: (json['additionalDirectories'] as List?)
          ?.map((item) => item as String)
          .toList(),
      meta: _optionalWireObject(json['_meta']),
      clearedFields: _clearedPatchFields(json, _patchFields),
    );
  }

  Map<String, dynamic> toJson() => {
    for (final field in _patchFields)
      if (clearedFields.contains(field)) field: null,
    'sessionId': sessionId,
    if (title != null) 'title': title,
    if (description != null) 'description': description,
    if (capabilities != null) 'capabilities': capabilities?.toJson(),
    if (state != null) 'state': state?.toJson(),
    if (cwd != null) 'cwd': cwd,
    if (additionalDirectories != null)
      'additionalDirectories': additionalDirectories,
    if (meta != null) '_meta': meta,
  };
}

/// Creates or changes an inter-session message in the enclosing transcript.
class SessionMessage extends SessionUpdate {
  static const _patchFields = {
    'senderSessionId',
    'recipientSessionId',
    'senderMessageId',
    'recipientMessageId',
    'content',
    '_meta',
  };

  final String messageId;
  final SessionId? senderSessionId;
  final SessionId? recipientSessionId;
  final String? senderMessageId;
  final String? recipientMessageId;
  final List<ContentBlock>? content;
  final Map<String, dynamic>? meta;

  /// Wire keys to clear explicitly. Omitted keys leave previous values intact.
  final Set<String> clearedFields;

  SessionMessage({
    required this.messageId,
    this.senderSessionId,
    this.recipientSessionId,
    this.senderMessageId,
    this.recipientMessageId,
    this.content,
    this.meta,
    this.clearedFields = const {},
  });

  factory SessionMessage.fromJson(Map<String, dynamic> json) => SessionMessage(
    messageId: json['messageId'] as String,
    senderSessionId: _optionalString(json['senderSessionId']),
    recipientSessionId: _optionalString(json['recipientSessionId']),
    senderMessageId: _optionalString(json['senderMessageId']),
    recipientMessageId: _optionalString(json['recipientMessageId']),
    content: _optionalMessageContent(json['content']),
    meta: _optionalWireObject(json['_meta']),
    clearedFields: _clearedPatchFields(json, _patchFields),
  );

  Map<String, dynamic> toJson() => {
    for (final field in _patchFields)
      if (clearedFields.contains(field)) field: null,
    'messageId': messageId,
    if (senderSessionId != null) 'senderSessionId': senderSessionId,
    if (recipientSessionId != null) 'recipientSessionId': recipientSessionId,
    if (senderMessageId != null) 'senderMessageId': senderMessageId,
    if (recipientMessageId != null) 'recipientMessageId': recipientMessageId,
    if (content case final blocks?)
      'content': blocks.map(const ContentBlockConverter().toJson).toList(),
    if (meta != null) '_meta': meta,
  };
}

/// Appends one content block to an inter-session message.
@JsonSerializable()
class SessionMessageChunk extends SessionUpdate {
  final String messageId;
  @ContentBlockConverter()
  final ContentBlock content;
  @JsonKey(name: '_meta', includeIfNull: false)
  final Map<String, dynamic>? meta;

  SessionMessageChunk({
    required this.messageId,
    required this.content,
    this.meta,
  });

  factory SessionMessageChunk.fromJson(Map<String, dynamic> json) =>
      _$SessionMessageChunkFromJson(_normalizeOptionalObjects(json, const []));

  Map<String, dynamic> toJson() => _$SessionMessageChunkToJson(this);
}

String? _optionalString(Object? value) => value is String ? value : null;

Set<String> _clearedPatchFields(
  Map<String, dynamic> json,
  Set<String> fields,
) => Set.unmodifiable(
  fields.where((field) => json.containsKey(field) && json[field] == null),
);

List<ContentBlock>? _optionalMessageContent(Object? value) {
  if (value is! List) return null;
  final blocks = <ContentBlock>[];
  for (final item in value.whereType<Map<String, dynamic>>()) {
    try {
      blocks.add(const ContentBlockConverter().fromJson(item));
    } on TypeError {
      // A malformed content block does not invalidate the message.
    } on ArgumentError {
      // A content block can contain invalid resource data.
    } on Exception {
      // A block can use an unknown content type.
    }
  }
  return blocks;
}
