import 'package:flutter_test/flutter_test.dart';
import 'package:viva_la_resistance/update_check.dart';

void main() {
  test('selects the first supported Android update ABI', () {
    expect(
      selectAndroidUpdateArch(['arm64-v8a', 'armeabi-v7a', 'armeabi']),
      'arm64-v8a',
    );
    expect(selectAndroidUpdateArch(['armeabi-v7a', 'armeabi']), 'armeabi-v7a');
    expect(selectAndroidUpdateArch(['x86_64', 'x86']), 'x86_64');
  });

  test('falls back to universal for unknown ABIs', () {
    expect(selectAndroidUpdateArch(['mips']), 'universal');
    expect(selectAndroidUpdateArch(const []), 'universal');
  });
}
