import 'package:flutter/widgets.dart';

void main() {
  runApp(const BenchApp());
}

class BenchApp extends StatefulWidget {
  const BenchApp({super.key});

  @override
  State<BenchApp> createState() => _BenchAppState();
}

class _BenchAppState extends State<BenchApp> {
  String _status = 'ready';

  @override
  Widget build(BuildContext context) {
    return Directionality(
      textDirection: TextDirection.ltr,
      child: Center(
        child: Column(
          mainAxisSize: MainAxisSize.min,
          children: [
            const Text('Vulpi Mobile Benchmark'),
            GestureDetector(
              onTap: () => setState(() => _status = 'pong'),
              child: Text(_status),
            ),
          ],
        ),
      ),
    );
  }
}
