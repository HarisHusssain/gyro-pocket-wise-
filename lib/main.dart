// ignore_for_file: deprecated_member_use

import 'dart:async';
import 'dart:math';
import 'package:flutter/material.dart';
import 'package:flutter/scheduler.dart';
import 'package:flutter/services.dart';
import 'package:sensors_plus/sensors_plus.dart';
import 'package:vibration/vibration.dart';

void main() {
  WidgetsFlutterBinding.ensureInitialized();
  runApp(const GlowingOrbApp());
}

class GlowingOrbApp extends StatelessWidget {
  const GlowingOrbApp({super.key});

  @override
  Widget build(BuildContext context) {
    return MaterialApp(
      debugShowCheckedModeBanner: false,
      theme: ThemeData.dark(),
      home: const GlowingOrbScreen(),
    );
  }
}

class _Particle {
  Offset pos;
  Offset vel;
  double radius;
  double life; // 1.0 -> 0.0
  double decay;
  Color color;

  _Particle({
    required this.pos,
    required this.vel,
    required this.radius,
    required this.life,
    required this.decay,
    required this.color,
  });
}

class GlowingOrbScreen extends StatefulWidget {
  const GlowingOrbScreen({super.key});

  @override
  State<GlowingOrbScreen> createState() => _GlowingOrbScreenState();
}

class _GlowingOrbScreenState extends State<GlowingOrbScreen>
    with SingleTickerProviderStateMixin {
  late final Ticker _ticker;
  StreamSubscription<AccelerometerEvent>? _accelSub;
  Timer? _respawnTimer;

  final Random _rng = Random();

  Size _arenaSize = Size.zero;
  Offset _ballPos = Offset.zero;
  Offset _ballVel = Offset.zero;
  final double _ballRadius = 50;

  // Filtered tilt acceleration (logical px/s^2 contribution)
  Offset _tiltAccel = Offset.zero;
  double _lastShakeMs = 0;
  int _lastWallHapticMs = 0;

  bool _isExploded = false;
  final List<_Particle> _particles = [];
  Duration _lastTick = Duration.zero;
  bool _canVibrate = false;

  @override
  void initState() {
    super.initState();
    _initHaptics();
    _ticker = createTicker(_onTick)..start();
    _accelSub = accelerometerEventStream(
      samplingPeriod: SensorInterval.gameInterval,
    ).listen(_onAccelerometer);
  }

  Future<void> _initHaptics() async {
    _canVibrate = await Vibration.hasVibrator();
  }

  void _onAccelerometer(AccelerometerEvent event) {
    // Smooth tilt slightly to reduce micro-jitter.
    // Note: X is inverted so tilting left rolls left in screen space.
    final targetX = -event.x * 260.0;
    final targetY = event.y * 260.0;
    _tiltAccel = Offset(
      _tiltAccel.dx * 0.75 + targetX * 0.25,
      _tiltAccel.dy * 0.75 + targetY * 0.25,
    );

    // Shake detection using magnitude delta from 1G (~9.81 m/s^2)
    final mag = sqrt(
      event.x * event.x + event.y * event.y + event.z * event.z,
    );
    final netForce = (mag - 9.81).abs();
    final nowMs = DateTime.now().millisecondsSinceEpoch.toDouble();

    if (!_isExploded && netForce > 25 && (nowMs - _lastShakeMs) > 1200) {
      _lastShakeMs = nowMs;
      _explodeOrb();
    }
  }

  void _explodeOrb() {
    if (_arenaSize == Size.zero) return;
    _isExploded = true;
    _particles.clear();

    const count = 500;
    final palette = [
      const Color(0xFF7DF9FF),
      const Color(0xFF00B4FF),
      const Color(0xFFB388FF),
      const Color(0xFFFFFFFF),
    ];

    for (int i = 0; i < count; i++) {
      final angle = _rng.nextDouble() * pi * 2;
      final speed = 120 + pow(_rng.nextDouble(), 0.6) * 680;
      final vel =
          Offset(cos(angle) * speed, sin(angle) * speed) + _ballVel * 0.35;

      _particles.add(
        _Particle(
          pos: _ballPos,
          vel: vel,
          radius: 1.8 + _rng.nextDouble() * 4.2,
          life: 1.0,
          decay: 0.75 + _rng.nextDouble() * 0.55,
          color: palette[_rng.nextInt(palette.length)],
        ),
      );
    }

    _triggerExplosionHaptic();

    _respawnTimer?.cancel();
    _respawnTimer = Timer(const Duration(seconds: 3), () {
      if (!mounted) return;
      setState(() {
        _isExploded = false;
        _particles.clear();
        _ballVel = Offset.zero;
      });
    });
  }

  Future<void> _triggerWallHaptic(double impactSpeed) async {
    final now = DateTime.now().millisecondsSinceEpoch;
    if (now - _lastWallHapticMs < 95) return;
    _lastWallHapticMs = now;

    if (_canVibrate) {
      final amp = (impactSpeed / 700).clamp(0.2, 1.0);
      await Vibration.vibrate(
        duration: 18,
        amplitude: (amp * 255).round(),
      );
    } else {
      await HapticFeedback.lightImpact();
    }
  }

  Future<void> _triggerExplosionHaptic() async {
    if (_canVibrate) {
      await Vibration.vibrate(
        pattern: [0, 45, 35, 90, 40, 140],
        intensities: [0, 180, 0, 255, 0, 220],
      );
    } else {
      await HapticFeedback.heavyImpact();
    }
  }

  void _onTick(Duration elapsed) {
    if (_arenaSize == Size.zero) {
      _lastTick = elapsed;
      return;
    }

    final dt = _lastTick == Duration.zero
        ? 0.016
        : ((elapsed - _lastTick).inMicroseconds / 1e6).clamp(0.001, 0.033);
    _lastTick = elapsed;

    if (!_isExploded) {
      _stepOrb(dt);
    } else {
      _stepParticles(dt);
    }

    setState(() {});
  }

  void _stepOrb(double dt) {
    const damping = 0.992;
    const restitution = 0.72;

    _ballVel = (_ballVel + _tiltAccel * dt) * damping;
    _ballPos += _ballVel * dt;

    final minX = _ballRadius;
    final maxX = max(_ballRadius, _arenaSize.width - _ballRadius);
    final minY = _ballRadius;
    final maxY = max(_ballRadius, _arenaSize.height - _ballRadius);

    double impactSpeed = 0;
    bool hit = false;

    if (_ballPos.dx < minX) {
      impactSpeed = max(impactSpeed, _ballVel.dx.abs());
      _ballPos = Offset(minX, _ballPos.dy);
      _ballVel = Offset(-_ballVel.dx * restitution, _ballVel.dy);
      hit = true;
    } else if (_ballPos.dx > maxX) {
      impactSpeed = max(impactSpeed, _ballVel.dx.abs());
      _ballPos = Offset(maxX, _ballPos.dy);
      _ballVel = Offset(-_ballVel.dx * restitution, _ballVel.dy);
      hit = true;
    }

    if (_ballPos.dy < minY) {
      impactSpeed = max(impactSpeed, _ballVel.dy.abs());
      _ballPos = Offset(_ballPos.dx, minY);
      _ballVel = Offset(_ballVel.dx, -_ballVel.dy * restitution);
      hit = true;
    } else if (_ballPos.dy > maxY) {
      impactSpeed = max(impactSpeed, _ballVel.dy.abs());
      _ballPos = Offset(_ballPos.dx, maxY);
      _ballVel = Offset(_ballVel.dx, -_ballVel.dy * restitution);
      hit = true;
    }

    if (hit && impactSpeed > 130) {
      _triggerWallHaptic(impactSpeed);
    }
  }

  void _stepParticles(double dt) {
    for (int i = _particles.length - 1; i >= 0; i--) {
      final p = _particles[i];
      p.vel = (p.vel + _tiltAccel * 0.35 * dt) * 0.975;
      p.pos += p.vel * dt;
      p.life -= p.decay * dt;

      if (p.pos.dx < 0 || p.pos.dx > _arenaSize.width) {
        p.vel = Offset(-p.vel.dx * 0.6, p.vel.dy);
        p.pos = Offset(p.pos.dx.clamp(0, _arenaSize.width), p.pos.dy);
      }
      if (p.pos.dy < 0 || p.pos.dy > _arenaSize.height) {
        p.vel = Offset(p.vel.dx, -p.vel.dy * 0.6);
        p.pos = Offset(p.pos.dx, p.pos.dy.clamp(0, _arenaSize.height));
      }

      if (p.life <= 0) {
        _particles.removeAt(i);
      }
    }
  }

  @override
  void dispose() {
    _respawnTimer?.cancel();
    _accelSub?.cancel();
    _ticker.dispose();
    super.dispose();
  }

  @override
  Widget build(BuildContext context) {
    return Scaffold(
      backgroundColor: const Color(0xFF07090F),
      body: SafeArea(
        child: LayoutBuilder(
          builder: (context, constraints) {
            final newSize = Size(constraints.maxWidth, constraints.maxHeight);
            if (_arenaSize != newSize) {
              _arenaSize = newSize;
              if (_ballPos == Offset.zero) {
                _ballPos = Offset(newSize.width / 2, newSize.height / 2);
              }
            }

            return Stack(
              children: [
                Positioned.fill(
                  child: CustomPaint(
                    painter: _OrbArenaPainter(
                      ballPos: _ballPos,
                      ballRadius: _ballRadius,
                      isExploded: _isExploded,
                      particles: _particles,
                    ),
                  ),
                ),
                Positioned(
                  top: 16,
                  left: 16,
                  right: 16,
                  child: Row(
                    mainAxisAlignment: MainAxisAlignment.spaceBetween,
                    children: [
                      Text(
                        _isExploded
                            ? 'SHATTERED'
                            : 'TILT TO ROLL · SHAKE TO EXPLODE',
                        style: const TextStyle(
                          letterSpacing: 1.4,
                          fontSize: 12,
                          color: Colors.white70,
                        ),
                      ),
                      TextButton(
                        onPressed: _explodeOrb,
                        child: const Text('Test Burst'),
                      ),
                    ],
                  ),
                ),
              ],
            );
          },
        ),
      ),
    );
  }
}

class _OrbArenaPainter extends CustomPainter {
  final Offset ballPos;
  final double ballRadius;
  final bool isExploded;
  final List<_Particle> particles;

  _OrbArenaPainter({
    required this.ballPos,
    required this.ballRadius,
    required this.isExploded,
    required this.particles,
  });

  @override
  void paint(Canvas canvas, Size size) {
    if (!isExploded) {
      final glowPaint = Paint()
        ..color = const Color(0xFF00D4FF).withValues(alpha: 0.55)
        ..maskFilter = const MaskFilter.blur(BlurStyle.normal, 28);
      canvas.drawCircle(ballPos, ballRadius * 1.15, glowPaint);

      final corePaint = Paint()
        ..shader = RadialGradient(
          center: const Alignment(-0.35, -0.35),
          radius: 0.85,
          colors: const [
            Colors.white,
            Color(0xFF67E8F9),
            Color(0xFF0284C7),
            Color(0xFF0F172A),
          ],
          stops: const [0.0, 0.35, 0.78, 1.0],
















        ).createShader(Rect.fromCircle(center: ballPos, radius: ballRadius));
      canvas.drawCircle(ballPos, ballRadius, corePaint);
      return;
    }

    final particlePaint = Paint()..blendMode = BlendMode.plus;
    for (final p in particles) {
      final alpha = p.life.clamp(0.0, 1.0);
      particlePaint.color = p.color.withValues(alpha: alpha);
      canvas.drawCircle(p.pos, p.radius * (0.4 + 0.6 * alpha), particlePaint);
    }
  }

  @override
  bool shouldRepaint(covariant _OrbArenaPainter oldDelegate) => true;
}
