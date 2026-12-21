import 'package:image_picker/image_picker.dart';
import 'image_upload_helper.dart';

/// Android / iOS: the system photo picker or the camera (image_picker).
/// Photos are scaled down so they upload quickly and stay under the 5 MB
/// limit of the support photo storage.
Future<ImageFileResult?> pickImageImpl({bool fromCamera = false}) async {
  final file = await ImagePicker().pickImage(
    source: fromCamera ? ImageSource.camera : ImageSource.gallery,
    maxWidth: 1600,
    maxHeight: 1600,
    imageQuality: 80,
  );
  if (file == null) return null;
  final bytes = await file.readAsBytes();
  final name = file.name.isNotEmpty ? file.name : 'photo.jpg';
  return ImageFileResult(bytes: bytes, fileName: name);
}
