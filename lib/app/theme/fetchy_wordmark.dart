import 'package:flutter/material.dart';

import 'fetchy_hook_icon.dart';

/// Fetchy's logotype: the app icon's own mark as the F, with "etchy" set
/// close beside it so the two read as one word.
///
/// An image rather than something drawn here, so Home shows exactly what the
/// launch screen shows — the same artwork, in the app icon's own colours,
/// with the letters shaded to match the mark at their height. Both are made
/// from the icon's source art by one generator; the launch screen's version
/// is res/drawable-*/splash_icon.png.
class FetchyWordmark extends StatelessWidget {
  const FetchyWordmark({super.key, this.height = 56});

  final double height;

  static const String asset = 'assets/brand/fetchy_logotype.png';

  @override
  Widget build(BuildContext context) {
    return Semantics(
      label: 'Fetchy',
      image: true,
      child: Image.asset(
        asset,
        height: height,
        fit: BoxFit.contain,
        filterQuality: FilterQuality.medium,
        excludeFromSemantics: true,
      ),
    );
  }
}

/// The launcher-icon lockup: the hook on a rounded brand-gradient tile.
///
/// Kept as an alias of [FetchyMarkTile] so the many call sites that grew up
/// around the old name keep working while there is only one implementation.
class FetchyMark extends StatelessWidget {
  const FetchyMark({super.key, this.size = 32});

  final double size;

  @override
  Widget build(BuildContext context) => FetchyMarkTile(size: size);
}
