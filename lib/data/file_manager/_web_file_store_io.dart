import 'dart:typed_data';

class WebFileStore {
  WebFileStore._();

  static Future<void> init() async {}

  static bool exists(String path) => false;

  static bool isDirectory(String path) => false;

  static Uint8List? read(String path) => null;

  static void write(String path, List<int> bytes, {DateTime? lastModified}) {}

  static void createFolder(String path) {}

  static void delete(String path) {}

  static void move(String fromPath, String toPath) {}

  static DateTime lastModified(String path) => DateTime(2023);

  static List<String> listChildren(String directory) => const [];
}
