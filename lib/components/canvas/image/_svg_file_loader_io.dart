import 'dart:io';

import 'package:flutter_svg/flutter_svg.dart';

SvgLoader createSvgFileLoader(File file) => SvgFileLoader(file);

File? extractSvgFile(SvgLoader loader) =>
    loader is SvgFileLoader ? loader.file : null;
