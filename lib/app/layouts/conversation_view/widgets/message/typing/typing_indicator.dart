import 'dart:math' as math;

import 'package:bluebubbles/app/components/m3e/m3e_motion.dart';
import 'package:bluebubbles/app/layouts/conversation_view/widgets/message/typing/typing_clipper.dart';
import 'package:bluebubbles/app/components/avatars/contact_avatar_widget.dart';
import 'package:bluebubbles/app/state/chat_state_scope.dart';
import 'package:bluebubbles/helpers/helpers.dart';
import 'package:bluebubbles/services/services.dart';
import 'package:flutter/material.dart';
import 'package:get/get.dart';

class TypingIndicator extends StatefulWidget {
  const TypingIndicator({
    super.key,
    this.visible,
    this.controller,
    this.scale = 1.0,
  });

  final bool? visible;
  final ConversationViewController? controller;
  final double scale;

  @override
  State<TypingIndicator> createState() => _TypingIndicatorState();
}

class _TypingIndicatorState extends State<TypingIndicator> with SingleTickerProviderStateMixin, ThemeHelpers {
  late final AnimationController _scaleController;
  late final CurvedAnimation _scaleCurve;
  late final Animation<double> _scaleAnimation;
  late final CurvedAnimation _fadeAnimation;

  /// Whether the bubble content is present in the tree (false only after the
  /// hide animation has fully completed).
  bool _isShowing = false;

  /// GetX worker that reacts to [ConversationViewController.showTypingIndicator]
  /// changes. Only created when a controller is provided.
  Worker? _visibilityWorker;

  bool get _currentVisibility => widget.controller?.showTypingIndicator.value ?? widget.visible ?? false;

  @override
  void initState() {
    super.initState();
    _scaleController = AnimationController(
      vsync: this,
      duration: Durations.short4,
    );
    _scaleCurve = CurvedAnimation(
      parent: _scaleController,
      curve: Easing.emphasizedDecelerate,
      reverseCurve: Easing.emphasizedAccelerate,
    );
    _scaleAnimation = Tween<double>(begin: 0.92, end: 1.0).animate(_scaleCurve);
    _fadeAnimation = CurvedAnimation(
      parent: _scaleController,
      curve: Easing.emphasizedDecelerate,
    );

    // After the hide animation finishes, remove the content from the tree so
    // it no longer occupies layout space.
    _scaleController.addStatusListener((status) {
      if (status == AnimationStatus.dismissed && mounted) {
        setState(() => _isShowing = false);
      }
    });

    _isShowing = _currentVisibility;
    if (_isShowing) {
      _scaleController.forward(from: 0.0);
    }

    // When a controller is provided, use a GetX worker to reliably observe
    // the reactive observable. This is more direct than relying on
    // didUpdateWidget, which can miss repaints for scale-only changes.
    if (widget.controller != null) {
      _visibilityWorker = ever(widget.controller!.showTypingIndicator, _onVisibilityChanged);
    }
  }

  void _onVisibilityChanged(bool isVisible) {
    if (!mounted) return;
    if (isVisible && !_isShowing) {
      setState(() => _isShowing = true);
      _scaleController.forward(from: 0.0);
    } else if (!isVisible && _isShowing) {
      // _scaleController status listener will set _isShowing = false once dismissed.
      _scaleController.reverse();
    }
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _scaleController.matchReducedMotion(context, Durations.short4);
  }

  @override
  void dispose() {
    _visibilityWorker?.dispose();
    _scaleCurve.dispose();
    _fadeAnimation.dispose();
    _scaleController.dispose();
    super.dispose();
  }

  Widget _buildBubble(BuildContext context) {
    return iOS || ChatStateScope.maybeChatOf(context) == null
        ? ClipPath(
            clipper: const TypingClipper(),
            child: Container(
              height: 50,
              width: 80,
              color: context.theme.colorScheme.surfaceContainerHighest,
              child: const Stack(
                alignment: Alignment.center,
                children: [
                  Positioned(
                    top: 15,
                    right: 12,
                    child: Row(
                      mainAxisSize: MainAxisSize.min,
                      children: [
                        AnimatedDot(index: 2),
                        AnimatedDot(index: 1),
                        AnimatedDot(index: 0),
                      ],
                    ),
                  )
                ],
              ),
            ),
          )
        : Row(
            mainAxisSize: MainAxisSize.min,
            children: [
              if (ChatStateScope.chatOf(context).handles.firstOrNull case final handle?)
                Padding(
                  padding: const EdgeInsets.only(left: 10, right: 10),
                  child: ContactAvatarWidget(
                    handle: handle,
                    size: 25,
                    fontSize: context.theme.textTheme.bodyMedium!.fontSize!,
                    borderThickness: 0.1,
                  ),
                ),
              const AnimatedDot(index: 2),
              const AnimatedDot(index: 1),
              const AnimatedDot(index: 0),
            ],
          );
  }

  @override
  Widget build(BuildContext context) {
    return AnimatedSize(
      duration: MediaQuery.disableAnimationsOf(context) ? Duration.zero : Durations.short4,
      curve: Easing.emphasizedDecelerate,
      child: _isShowing
          ? FadeTransition(
              opacity: _fadeAnimation,
              child: ScaleTransition(
                scale: _scaleAnimation,
                // Anchor the grow/shrink at the bottom-left — the tail of the
                // speech bubble — so it feels like a real iMessage bubble.
                alignment: Alignment.bottomLeft,
                child: Padding(
                  padding: const EdgeInsets.only(top: 5),
                  child: _buildBubble(context),
                ),
              ),
            )
          : const SizedBox.shrink(),
    );
  }
}

class AnimatedDot extends StatefulWidget {
  final int index;
  const AnimatedDot({super.key, required this.index});

  @override
  State<AnimatedDot> createState() => _AnimatedDotState();
}

class _AnimatedDotState extends State<AnimatedDot> with SingleTickerProviderStateMixin, ThemeHelpers {
  late final AnimationController _controller;
  late final Animation animation;
  bool _still = false;

  @override
  void initState() {
    super.initState();
    _controller = AnimationController(vsync: this, duration: const Duration(milliseconds: 700));

    animation = Tween(
      begin: 0.0,
      end: math.pi,
    ).animate(_controller);
  }

  @override
  void didChangeDependencies() {
    super.didChangeDependencies();
    _still = MediaQuery.disableAnimationsOf(context);
    if (_still) {
      _controller.stop();
    } else if (!_controller.isAnimating) {
      _controller.repeat();
    }
  }

  @override
  void dispose() {
    _controller.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    if (iOS) {
      return AnimatedBuilder(
        animation: animation,
        builder: (context, child) {
          final amt = _still ? 10.0 : _waveAmount();
          return Container(
            decoration: BoxDecoration(
              color: ThemeSvc.inDarkMode(context)
                  ? context.theme.colorScheme.surfaceContainerHighest.lightenPercent(amt)
                  : context.theme.colorScheme.surfaceContainerHighest.darkenPercent(amt),
              shape: BoxShape.circle,
            ),
            width: 10,
            height: 10,
            margin: const EdgeInsets.symmetric(horizontal: 2),
          );
        },
      );
    } else {
      return AnimatedBuilder(
        animation: animation,
        builder: (context, child) {
          final amt = _still ? 10.0 : _waveAmount();
          // The Row centers each dot, so the bottom padding this replaces moved it by half its value.
          return Transform.translate(
            offset: Offset(0, -amt / 2),
            child: Container(
              decoration: BoxDecoration(
                color: context.theme.colorScheme.surfaceContainerHighest,
                shape: BoxShape.circle,
              ),
              width: 4,
              height: 4,
              margin: const EdgeInsets.symmetric(horizontal: 2),
            ),
          );
        },
      );
    }
  }

  double _waveAmount() =>
      (math.sin(animation.value + (widget.index) * math.pi / 4).abs() * 20).clamp(1, 20).toDouble();
}
