import 'dart:io';

import 'package:flutter/foundation.dart';
import 'package:flutter_svg/flutter_svg.dart';

SvgLoader createSvgFileLoader(File file) => SvgBytesLoader(Uint8List(0));

File? extractSvgFile(SvgLoader loader) => null;
