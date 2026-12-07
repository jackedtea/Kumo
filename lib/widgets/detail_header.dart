// This file is part of Kumo.
// Copyright (C) 2026 Nam <namicedtea@gmail.com>
// SPDX-License-Identifier: GPL-3.0-or-later
// See the LICENSE file at the app root for the full notice.

import 'dart:math' as math;
import 'dart:ui' show ImageFilter;

import 'package:cached_network_image/cached_network_image.dart';
import 'package:flutter/material.dart';
import 'package:flutter/services.dart';
import 'package:go_router/go_router.dart';

import '../app/tokens.dart';
import '../l10n/app_localizations.dart';
import 'backdrop_header.dart';
import 'gradient_art.dart';
import 'remote_art.dart';

/// A wide backdrop with the poster hanging off its bottom-left corner, the
/// titles beside it, and the actions in a row underneath.
///
/// Replaces the scrim-and-title arrangement of [BackdropHeader] on the series
/// screen: a series' primary image is a portrait poster, and stretching that
/// across the top of the window cropped it to a chin and a shoulder. Here the
/// two pictures do the two jobs — the backdrop sets the scene, the poster is
/// the thing itself, and neither is asked to be the other's shape.
class DetailHeader extends StatelessWidget {
  const DetailHeader({
    super.key,
    required this.seed,
    required this.title,
    required this.actionBar,
    this.originalTitle,
    this.caption,
    this.facts = const <Widget>[],
    this.backdropUrl,
    this.posterUrl,
    this.logoUrl,
    this.aside,
  });

  /// Decides the placeholder gradient's hue, so a title keeps its colour.
  final String seed;

  final String title;

  /// The title in the language it was made in. Null, or the same string as
  /// [title], draws nothing — a second line repeating the first is noise.
  final String? originalTitle;

  /// One muted line under the facts: "3 seasons · 28 episodes".
  final String? caption;

  /// The year range, the certificate and the rating, in that order. Wrapped
  /// rather than laid out in a row: three of them do not fit beside a poster
  /// on a narrow window, and a second line beats an overflow.
  final List<Widget> facts;

  /// Wide artwork. Null falls back to the gradient rather than to the poster,
  /// which is the wrong shape for the space.
  final Uri? backdropUrl;

  final Uri? posterUrl;

  /// The title as artwork. Drawn in place of the [title] text where there is
  /// one; null, or a picture that fails to load, writes the title out.
  final Uri? logoUrl;

  /// What can be done to the item, drawn under the whole block.
  final Widget actionBar;

  /// A third column to the right of the titles on a wide window — the
  /// overview, so the width beside the titles carries words rather than
  /// nothing. Not drawn on a phone, which has no width for it; the page puts
  /// the same thing under the header there instead.
  final Widget? aside;

  @override
  Widget build(BuildContext context) {
    final spacing = context.spacing;
    final scheme = context.colors;
    final texts = context.texts;
    final size = context.windowSize;
    final screenH = spacing.screenHorizontal(size);

    final wide = !size.isCompact;
    final posterWidth = wide ? 200.0 : 118.0;
    final posterHeight = posterWidth * 3 / 2;

    // How far the poster rises into the backdrop. Under a fifth of it: enough
    // to read as one block rather than two stacked panels, little enough that
    // the titles beside it still land on the page's own surface.
    final overlap = posterHeight * 0.18;

    // A logo starts level with the poster's top edge, in the strip where the
    // backdrop has already faded into the page; written-out titles start
    // below the seam, on the page's own surface, however many lines they
    // run to.
    final hasLogo = logoUrl != null;
    final titlesTop = hasLogo ? 0.0 : overlap + spacing.sm;

    final second = originalTitle?.trim() ?? '';
    final showsSecond = second.isNotEmpty && second != title;

    // A phone centres a short block in the narrow space beside the poster.
    // A wide window has the width of the page beside it, and centring there
    // stranded the titles half a screen from the poster they name, with the
    // actions in a row of their own further off still — so it reads left to
    // right instead, the actions under the titles.
    final textAlign = wide ? TextAlign.start : TextAlign.center;
    final wrapAlign = wide ? WrapAlignment.start : WrapAlignment.center;

    final titles = Column(
      mainAxisSize: MainAxisSize.min,
      // From the top on a wide window, level with the overview beside it:
      // centred against the taller poster, the titles sat lower than the
      // paragraph next to them and the two columns read as misaligned. From
      // the top with a logo too, which is meant to sit level with the poster.
      mainAxisAlignment: wide || hasLogo
          ? MainAxisAlignment.start
          : MainAxisAlignment.center,
      crossAxisAlignment: wide
          ? CrossAxisAlignment.start
          : CrossAxisAlignment.center,
      children: <Widget>[
        _TitleLogo(
          url: logoUrl,
          title: title,
          maxHeight: wide ? 120 : 72,
          alignment: wide ? Alignment.centerLeft : Alignment.center,
          fallback: Text(
            title,
            textAlign: textAlign,
            maxLines: 3,
            overflow: TextOverflow.ellipsis,
            style: (wide ? texts.headlineMedium : texts.titleLarge)?.copyWith(
              fontWeight: FontWeight.w700,
            ),
          ),
        ),
        if (showsSecond) ...<Widget>[
          SizedBox(height: spacing.xs),
          Text(
            second,
            textAlign: textAlign,
            maxLines: 2,
            overflow: TextOverflow.ellipsis,
            style: texts.bodyMedium?.copyWith(
              color: scheme.onSurfaceVariant,
              fontWeight: FontWeight.w600,
            ),
          ),
        ],
        if (facts.isNotEmpty) ...<Widget>[
          SizedBox(height: spacing.md),
          Wrap(
            alignment: wrapAlign,
            crossAxisAlignment: WrapCrossAlignment.center,
            spacing: spacing.md,
            runSpacing: spacing.sm,
            children: facts,
          ),
        ],
        if ((caption ?? '').isNotEmpty) ...<Widget>[
          SizedBox(height: spacing.sm),
          Text(
            caption!,
            textAlign: textAlign,
            style: texts.bodySmall?.copyWith(color: scheme.onSurfaceVariant),
          ),
        ],
        if (wide) ...<Widget>[SizedBox(height: spacing.md), actionBar],
      ],
    );

    return LayoutBuilder(
      builder: (context, constraints) {
        // 16:9, which is the shape the server generates backdrops in, capped
        // so a desktop window does not open on half a screen of sky. The cap
        // grows with a wide window: a fixed 280 across 1400px showed a third
        // of the picture's height — a band of torsos with the faces cut off.
        final width = constraints.maxWidth;
        final backdrop = wide
            ? (width * 0.36).clamp(280.0, 520.0)
            : math.min(width * 9 / 16, 280.0);

        return Stack(
          children: <Widget>[
            Positioned(
              top: 0,
              left: 0,
              right: 0,
              height: backdrop,
              child: _Backdrop(seed: seed, artUrl: backdropUrl),
            ),
            Padding(
              padding: EdgeInsets.only(top: backdrop - overlap),
              child: Column(
                mainAxisSize: MainAxisSize.min,
                children: <Widget>[
                  Padding(
                    padding: EdgeInsets.symmetric(horizontal: screenH),
                    child: Row(
                      // The poster is what hangs into the picture; the words
                      // never do. Centring the two against each other looked
                      // right until a series with a second title and a long
                      // one made the text the taller of the two — and then it
                      // was the titles that rode up over the artwork and the
                      // poster that came unstuck from the corner it hangs off.
                      crossAxisAlignment: CrossAxisAlignment.start,
                      children: <Widget>[
                        _Poster(
                          seed: seed,
                          artUrl: posterUrl,
                          width: posterWidth,
                          height: posterHeight,
                        ),
                        SizedBox(width: wide ? spacing.xl : spacing.lg),
                        Expanded(
                          flex: 5,
                          child: Padding(
                            padding: EdgeInsets.only(top: titlesTop),
                            child: ConstrainedBox(
                              // Short titles centre against what is left of
                              // the poster instead of hanging from its top.
                              constraints: BoxConstraints(
                                minHeight: posterHeight - titlesTop,
                              ),
                              child: titles,
                            ),
                          ),
                        ),
                        if (wide && aside != null) ...<Widget>[
                          SizedBox(width: spacing.xl),
                          Expanded(
                            // A little wider than the titles: a paragraph
                            // wants a longer line than a name does.
                            flex: 6,
                            child: Padding(
                              // Level with the titles beside it.
                              padding: EdgeInsets.only(top: titlesTop),
                              child: aside,
                            ),
                          ),
                        ],
                      ],
                    ),
                  ),
                  if (!wide) ...<Widget>[
                    SizedBox(height: spacing.lg),
                    actionBar,
                  ] else
                    SizedBox(height: spacing.md),
                ],
              ),
            ),
            // Last, so it stays reachable over both pictures.
            SafeArea(
              child: Padding(
                padding: EdgeInsets.symmetric(horizontal: spacing.md),
                child: Align(
                  alignment: Alignment.topLeft,
                  child: CircleControl(
                    icon: Icons.arrow_back_rounded,
                    tooltip: AppLocalizations.of(context).actionBack,
                    onPressed: () {
                      if (context.canPop()) context.pop();
                    },
                  ),
                ),
              ),
            ),
          ],
        );
      },
    );
  }
}

/// The wide picture, ending in the colour of the page it sits on.
class _Backdrop extends StatelessWidget {
  const _Backdrop({required this.seed, this.artUrl});

  final String seed;
  final Uri? artUrl;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;

    // Light status-bar icons over the picture, which is under them whenever
    // the header is at the top of the screen; the page below annotates its
    // own colour once it scrolls up there instead.
    return AnnotatedRegion<SystemUiOverlayStyle>(
      value: SystemUiOverlayStyle.light,
      child: Stack(
        fit: StackFit.expand,
        children: <Widget>[
          GradientArt(seed: seed),
          // Even taller, the band is still shorter than the picture. What it
          // loses goes mostly from the foot, which fades into the page anyway,
          // rather than from the head, where the faces and titles are.
          RemoteArt(url: artUrl, alignment: const Alignment(0, -0.6)),
          // A shade along the top edge only, under the status bar: white icons
          // over a pale poster were unreadable, and this is the strip of the
          // picture the clock covers anyway.
          Align(
            alignment: Alignment.topCenter,
            child: SizedBox(
              height: context.systemTopInset * 2.5,
              width: double.infinity,
              child: const DecoratedBox(
                decoration: BoxDecoration(
                  gradient: LinearGradient(
                    begin: Alignment.topCenter,
                    end: Alignment.bottomCenter,
                    colors: <Color>[Color(0x66000000), Color(0x00000000)],
                  ),
                ),
              ),
            ),
          ),
          // Only the bottom third, unlike the old header: nothing is written
          // over the middle of this picture any more, so darkening it would
          // cost the artwork for nothing. The fade is there to end the picture
          // in the page's own colour rather than at a visible seam.
          DecoratedBox(
            decoration: BoxDecoration(
              gradient: LinearGradient(
                begin: Alignment.topCenter,
                end: Alignment.bottomCenter,
                colors: <Color>[
                  Colors.transparent,
                  scheme.surface.withValues(alpha: 0.7),
                  scheme.surface,
                ],
                stops: const <double>[0.62, 0.88, 1.0],
              ),
            ),
          ),
        ],
      ),
    );
  }
}

class _Poster extends StatelessWidget {
  const _Poster({
    required this.seed,
    required this.width,
    required this.height,
    this.artUrl,
  });

  final String seed;
  final Uri? artUrl;
  final double width;
  final double height;

  @override
  Widget build(BuildContext context) {
    return Container(
      width: width,
      height: height,
      decoration: BoxDecoration(
        borderRadius: context.radii.cardAll,
        // The poster hangs half over a picture and half over the page, and
        // without a shadow the half over the page has no edge at all.
        boxShadow: <BoxShadow>[
          BoxShadow(
            color: Colors.black.withValues(alpha: 0.35),
            blurRadius: 16,
            offset: const Offset(0, 6),
          ),
        ],
      ),
      child: ClipRRect(
        borderRadius: context.radii.cardAll,
        child: Stack(
          fit: StackFit.expand,
          children: <Widget>[
            GradientArt(seed: seed),
            RemoteArt(url: artUrl),
          ],
        ),
      ),
    );
  }
}

/// The title as the show's own lettering, or [fallback] — the title written
/// out — where there is no logo or it will not load.
///
/// A logo is a transparent cut-out made for some background its makers
/// chose, very often white for a dark one, and here it sits on the page's
/// surface in whichever theme is on. A soft halo in the opposite of the
/// surface's tone, behind it, keeps a white logo legible on a light page and
/// a black one on a dark page, and is barely there behind one that already
/// contrasts. Logos also come in every shape from a long banner to nearly
/// square, so the picture is fitted inside [maxHeight] and the column's
/// width and never enlarged past its own size.
class _TitleLogo extends StatelessWidget {
  const _TitleLogo({
    required this.url,
    required this.title,
    required this.maxHeight,
    required this.alignment,
    required this.fallback,
  });

  final Uri? url;
  final String title;
  final double maxHeight;
  final Alignment alignment;
  final Widget fallback;

  @override
  Widget build(BuildContext context) {
    final source = url;
    if (source == null) return fallback;

    final halo = context.colors.onSurface.withValues(alpha: 0.45);

    // The title stays what a screen reader hears; the picture says nothing.
    return Semantics(
      label: title,
      header: true,
      excludeSemantics: true,
      child: ConstrainedBox(
        constraints: BoxConstraints(maxHeight: maxHeight),
        child: CachedNetworkImage(
          imageUrl: source.toString(),
          fadeInDuration: const Duration(milliseconds: 180),
          // Nothing fades out under the logo: a placeholder cross-fading
          // with it drew the two on top of each other.
          fadeOutDuration: Duration.zero,
          // Blank room, not the title, while the logo is on its way: the
          // title written out and then swapped for the logo a second later
          // read as a flicker, the two overlapping mid-swap. The room is the
          // logo's height cap, so the facts below barely move when it lands.
          // A logo already in the cache skips this; one that fails writes
          // the title out.
          placeholder: (_, _) => SizedBox(height: maxHeight),
          errorWidget: (_, _, _) => fallback,
          imageBuilder: (context, image) {
            Widget picture(Color? tint) => Image(
              image: image,
              fit: BoxFit.contain,
              alignment: alignment,
              color: tint,
              colorBlendMode: tint == null ? null : BlendMode.srcIn,
            );

            return Stack(
              alignment: alignment,
              children: <Widget>[
                ImageFiltered(
                  imageFilter: ImageFilter.blur(sigmaX: 3, sigmaY: 3),
                  child: picture(halo),
                ),
                picture(null),
              ],
            );
          },
        ),
      ),
    );
  }
}

/// The certificate, in the filled box the design draws it in.
class CertificateBox extends StatelessWidget {
  const CertificateBox({super.key, required this.certificate});

  final String certificate;

  @override
  Widget build(BuildContext context) {
    final scheme = context.colors;

    return Container(
      padding: EdgeInsets.symmetric(
        horizontal: context.spacing.sm,
        vertical: 2,
      ),
      decoration: BoxDecoration(
        color: scheme.surfaceContainerHighest,
        borderRadius: context.radii.chipAll,
      ),
      child: Text(
        certificate,
        style: context.texts.labelMedium?.copyWith(color: scheme.onSurface),
      ),
    );
  }
}

/// "7.7" beside a star.
class RatingLabel extends StatelessWidget {
  const RatingLabel({super.key, required this.rating});

  final double rating;

  @override
  Widget build(BuildContext context) {
    return Row(
      mainAxisSize: MainAxisSize.min,
      children: <Widget>[
        Icon(Icons.star_rounded, size: 18, color: context.semantic.ratingStar),
        SizedBox(width: context.spacing.xs),
        Text(
          rating.toStringAsFixed(1),
          style: context.texts.bodyMedium?.copyWith(
            color: context.colors.onSurface,
          ),
        ),
      ],
    );
  }
}
