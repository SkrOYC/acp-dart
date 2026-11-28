import 'dart:io';

class TypeScriptPeer {
  const TypeScriptPeer(this.version);

  final String version;

  bool get isPublished => version == '2.12.0';

  Object get skipReason {
    if (isPublished) {
      return Platform.environment['ACP_TYPESCRIPT_PEER'] == '1'
          ? false
          : 'Set ACP_TYPESCRIPT_PEER=1 after installing tool/typescript_peer';
    }
    final sdkRoot = Platform.environment['ACP_TYPESCRIPT_SDK_DIR'];
    return sdkRoot == null || sdkRoot.isEmpty
        ? 'Set ACP_TYPESCRIPT_SDK_DIR to a local TypeScript SDK v1.5.0 clone'
        : false;
  }

  Map<String, String> get environment => {'ACP_INTEROP_SDK': version};
}

const publishedTypeScriptPeer = TypeScriptPeer('2.12.0');
const typeScriptPeers = [TypeScriptPeer('1.5.0'), publishedTypeScriptPeer];
