import 'package:acp_dart/src/schema.dart';
import 'package:json_annotation/json_annotation.dart';

class EmbeddedResourceResourceConverter
    implements JsonConverter<EmbeddedResourceResource, Map<String, dynamic>> {
  const EmbeddedResourceResourceConverter();

  @override
  EmbeddedResourceResource fromJson(Map<String, dynamic> json) {
    if (json['uri'] is! String) {
      throw const FormatException('Expected an embedded resource URI');
    }
    if (json['text'] is String) {
      return TextResourceContents.fromJson(json);
    }
    if (json['blob'] is String) {
      return BlobResourceContents.fromJson(json);
    }
    throw const FormatException('Unknown EmbeddedResourceResource type');
  }

  @override
  Map<String, dynamic> toJson(EmbeddedResourceResource object) {
    if (object is TextResourceContents) {
      return object.toJson();
    } else if (object is BlobResourceContents) {
      return object.toJson();
    } else {
      throw Exception(
        'Unknown EmbeddedResourceResource type: ${object.runtimeType}',
      );
    }
  }
}
