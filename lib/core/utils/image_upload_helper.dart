import 'dart:typed_data';
import 'image_upload_helper_stub.dart'
    if (dart.library.html) 'image_upload_helper_web.dart' as impl;

class ImageFileResult {
  final Uint8List bytes;
  final String fileName;
  const ImageFileResult({required this.bytes, required this.fileName});
}

class ImageUploadHelper {
  /// Lets the user choose a photo. On Android / iOS [fromCamera] opens the
  /// camera instead of the gallery; on the web the browser's file picker is
  /// used (phones' browsers offer the camera there themselves).
  /// Returns null when the user cancels.
  static Future<ImageFileResult?> pickImage({bool fromCamera = false}) => impl.pickImageImpl(fromCamera: fromCamera);
}
