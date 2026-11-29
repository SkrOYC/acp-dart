part of 'schema.dart';

/// Client support for restricted child sessions and inter-session messages.
///
/// An empty object under [ClientCapabilities.subagents] advertises support. Child associations and inter-session updates require that capability.
@JsonSerializable()
class SubagentCapabilities {
  @JsonKey(name: '_meta', includeIfNull: false)
  final Map<String, dynamic>? meta;

  const SubagentCapabilities({this.meta});

  factory SubagentCapabilities.fromJson(Map<String, dynamic> json) =>
      _$SubagentCapabilitiesFromJson(_normalizeOptionalObjects(json, const []));

  Map<String, dynamic> toJson() => _$SubagentCapabilitiesToJson(this);
}

/// Client-initiated changes permitted for one child session. A child requires its own capabilities even when the agent supports the same operation on ordinary sessions.
@JsonSerializable(explicitToJson: true)
class SubagentSessionCapabilities {
  @JsonKey(name: '_meta', includeIfNull: false)
  final Map<String, dynamic>? meta;

  /// Permits `session/cancel` for this child's current work without closing the session. A `null` value disables this action.
  @JsonKey(includeIfNull: false)
  final SessionCancelCapabilities? cancel;

  const SubagentSessionCapabilities({this.meta, this.cancel});

  factory SubagentSessionCapabilities.fromJson(Map<String, dynamic> json) =>
      _$SubagentSessionCapabilitiesFromJson(
        _normalizeOptionalObjects(json, ['cancel']),
      );

  Map<String, dynamic> toJson() => _$SubagentSessionCapabilitiesToJson(this);
}

/// Capability marker for cancelling a child's current work without ending the session. An empty object enables cancellation.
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

/// Complete snapshot of a child session's foreground work. An idle child can be given more work and may still emit background updates.
sealed class StateUpdate {
  final Map<String, dynamic>? meta;

  const StateUpdate({this.meta});

  String get state;

  /// Decodes known states and preserves unrecognized state strings and their fields as [CustomStateUpdate]. Throws [FormatException] if `state` is missing or is not a string.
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

/// Foreground work is in progress for the child.
class RunningStateUpdate extends StateUpdate {
  const RunningStateUpdate({super.meta});

  @override
  String get state => 'running';
}

/// Foreground work is blocked until the user takes an action.
class RequiresActionStateUpdate extends StateUpdate {
  const RequiresActionStateUpdate({super.meta});

  @override
  String get state => 'requires_action';
}

/// The agent can't confirm the child's foreground activity. A previously reported state can still be shown as last known. This snapshot leaves work, requests, and capabilities in place.
class UnknownStateUpdate extends StateUpdate {
  const UnknownStateUpdate({super.meta});

  @override
  String get state => 'unknown';
}

/// A state value defined by a future protocol version or an extension.
class CustomStateUpdate extends StateUpdate {
  @override
  final String state;

  /// Unmodifiable copy of the custom state fields. Re-encoding uses [state] as the discriminator.
  final Map<String, dynamic> fields;

  CustomStateUpdate({required this.state, required Map<String, dynamic> fields})
    : fields = Map.unmodifiable(fields),
      super(meta: _optionalWireObject(fields['_meta']));

  @override
  Map<String, dynamic> toJson() => {...fields, 'state': state};
}

/// The child has no active foreground work and remains available for further delegation.
class IdleStateUpdate extends StateUpdate {
  /// Why foreground work ended. `null` means no reason was reported. Custom reason strings retain their wire fields in [customFields].
  final String? stopReason;

  /// Failure details decoded for the `error` stop reason.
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
  /// The JSON-RPC error code. When decoding a child state, it must be a signed 32-bit integer.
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

/// Announces a child or patches its association in the immediate parent's session.
///
/// The enclosing notification names the parent and [sessionId] names the child. The first update announces ownership and precedes live traffic naming the child. Later patches leave ownership intact.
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

  /// Opaque identifier of the child, unique on the connection. It stays the same when the parent delegates more work to it.
  final SessionId sessionId;

  /// Display title supplied by the parent. Titles can repeat. An unset title allows the client to choose a fallback.
  final String? title;

  /// Display description of the child's role, separate from the instructions and messages sent to it.
  final String? description;

  /// Replaces the child's whole capability set when supplied. An unset set permits no client-initiated changes. Capabilities replayed before a successful `session/load` reply are historical.
  final SubagentSessionCapabilities? capabilities;

  /// Replaces the whole foreground-work snapshot when supplied. Clearing it leaves activity unconfirmed. State replayed before a successful `session/load` reply is historical.
  final StateUpdate? state;

  /// Absolute working directory for the child and default for its terminals. When unset, it inherits the immediate parent's effective working directory.
  final String? cwd;

  /// Complete list of additional absolute workspace roots. An empty list removes all additional roots. An unset value inherits the immediate parent's list independently of [cwd].
  final List<String>? additionalDirectories;
  final Map<String, dynamic>? meta;

  /// Wire keys emitted as explicit `null`, such as `cwd` or `_meta`. A non-null field value takes precedence over its clear entry.
  final Set<String> clearedFields;

  /// Creates a child announcement or patch. A `null` field is omitted unless its wire key is in [clearedFields]. Omitted fields keep their previous values.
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

/// Creates or patches an inter-session message in the enclosing transcript.
///
/// [messageId] identifies one transcript's view. Sender and recipient references can correlate it with a view of the same message in another transcript.
class SessionMessage extends SessionUpdate {
  static const _patchFields = {
    'senderSessionId',
    'recipientSessionId',
    'senderMessageId',
    'recipientMessageId',
    'content',
    '_meta',
  };

  /// The message's ID within the enclosing transcript. Use it to associate upserts and [SessionMessageChunk] updates on that session.
  final String messageId;

  /// Session that sent the message. An unset sender is unknown and can be supplied by a later patch.
  final SessionId? senderSessionId;

  /// Session that received the message. An unset recipient is unknown and can be supplied by a later patch.
  final SessionId? recipientSessionId;

  /// On an incoming view, the ID of the same message's outgoing view in the sender's transcript. It can arrive after content starts streaming.
  final String? senderMessageId;

  /// On an outgoing view, the ID of the same message's incoming view in the recipient's transcript. It can arrive after content starts streaming.
  final String? recipientMessageId;

  /// Replaces all content when supplied. An empty list clears the content. An omitted value leaves existing content intact.
  final List<ContentBlock>? content;
  final Map<String, dynamic>? meta;

  /// Wire keys emitted as explicit `null`, such as `content` or `senderMessageId`. A non-null field value takes precedence over its clear entry.
  final Set<String> clearedFields;

  /// Creates a message or patches an existing view. Omitted fields keep their previous values. Use [clearedFields] to remove a previously reported value.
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
    content: decodeValidWireList(
      json['content'],
      const ContentBlockConverter().fromJson,
    ),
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

/// Appends a content block to an inter-session message. Its [SessionMessage] upsert can arrive before, between, or after chunks.
@JsonSerializable()
class SessionMessageChunk extends SessionUpdate {
  /// The message ID in this chunk's enclosing session. Match it to [SessionMessage.messageId] in the same transcript.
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
