import 'package:material_ui/material_ui.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:shader_fun/shader_fun.dart';

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  group('Image pass switch', () {
    test('turns the Image pass off and on again', () async {
      final controller = ShaderController(
        initialProject: ShaderProject.empty(),
      );
      addTearDown(controller.dispose);
      await controller.compileAllPasses();
      expect(controller.isImagePassEnabled, isTrue);

      var notified = 0;
      controller.addListener(() => notified++);

      expect(await controller.setImagePassEnabled(false), isTrue);
      expect(controller.isImagePassEnabled, isFalse);
      expect(controller.project.imagePass!.enabled, isFalse);
      expect(controller.currentImage, isNull);
      expect(notified, greaterThan(0));

      // Asking for the state it is already in changes nothing.
      notified = 0;
      expect(await controller.setImagePassEnabled(false), isTrue);
      expect(notified, 0);

      expect(await controller.setImagePassEnabled(true), isTrue);
      expect(controller.isImagePassEnabled, isTrue);
      expect(controller.project.imagePass!.enabled, isTrue);
    });

    test(
      'a project started with the Image pass off compiles without it',
      () async {
        final project = ShaderProject.empty();
        // Code that does not compile, to show the pass is left out.
        project.imagePass!
          ..code = 'void mainImage(out vec4 c, in vec2 p) { c = nope; }'
          ..enabled = false;
        final controller = ShaderController(initialProject: project);
        addTearDown(controller.dispose);

        expect(await controller.compileAllPasses(), isTrue);
        expect(controller.lastError, isNull);
        expect(controller.isImagePassEnabled, isFalse);
      },
    );

    test('the switch is not saved with the project', () {
      final project = ShaderProject.empty();
      project.imagePass!.enabled = false;
      final reloaded = ShaderProject.fromJson(project.toJson());
      expect(reloaded.imagePass!.enabled, isTrue);
    });

    testWidgets('the viewport shows no loading placeholder while it is off', (
      tester,
    ) async {
      final controller = ShaderController(
        initialProject: ShaderProject.empty(),
      );
      await tester.runAsync(() => controller.setImagePassEnabled(false));

      await tester.pumpWidget(
        MaterialApp(
          home: SizedBox(
            width: 400,
            height: 300,
            child: ShaderViewport(controller: controller),
          ),
        ),
      );
      expect(find.text('Loading shader...'), findsNothing);
      expect(find.text('Compiling shader...'), findsNothing);
      expect(find.byType(CircularProgressIndicator), findsNothing);

      // A frame drawn while it is off brings no picture.
      await tester.runAsync(() => controller.renderSingleFrame(force: true));
      await tester.pump();
      expect(controller.currentImage, isNull);

      // Without Impeller, as in tests, the canvas fallback draws the picture
      // again once the pass is back on.
      await tester.runAsync(() async {
        await controller.setImagePassEnabled(true);
        await controller.renderSingleFrame(force: true);
      });
      await tester.pump();
      expect(controller.currentImage, isNotNull);

      await tester.pumpWidget(const SizedBox());
      controller.dispose();
    });
  });
}
