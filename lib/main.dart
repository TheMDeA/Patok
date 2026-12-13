import 'package:material_ui/material_ui.dart';
import 'package:flutter/services.dart';


import 'src/services.dart';
import 'src/theme.dart';
import 'src/ui/app_scope.dart';
import 'src/ui/home_screen.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final settings = await SettingsService.load();
  final library = await MapLibrary.load();
  final renderService = RenderService();
  final importService = ImportService(library, renderService);
  final thumbnailService = ThumbnailService(renderService);
  final locationService = LocationService();
  final gnssService = GnssService()..start();
  // The GNSS stream can't start before location permission exists, so
  // the first start() (above) may die silently; retry it the moment
  // permission is granted instead of leaving the satellite count blank
  // until the next app restart.
  locationService.onPermissionGranted = gnssService.ensureStarted;
  final trackRecorder = TrackRecorder(locationService);
  final fieldData = await FieldDataStore.load();
  final localGrids = await library.dxfLocalGrids();

  // Edge-to-edge for the full-bleed map.
  SystemChrome.setEnabledSystemUIMode(SystemUiMode.edgeToEdge);

  runApp(
    AppScope(
      library: library,
      renderService: renderService,
      importService: importService,
      thumbnailService: thumbnailService,
      locationService: locationService,
      gnssService: gnssService,
      trackRecorder: trackRecorder,
      settings: settings,
      fieldData: fieldData,
      localGrids: localGrids,
      child: PatokApp(settings: settings),
    ),
  );
}

class PatokApp extends StatefulWidget {
  const PatokApp({super.key, required this.settings});
  final SettingsService settings;

  @override
  State<PatokApp> createState() => _PatokAppState();
}

class _PatokAppState extends State<PatokApp> {
  @override
  Widget build(BuildContext context) {
    return ValueListenableBuilder<bool>(
      valueListenable: widget.settings.sunlightModeListenable,
      builder: (context, sunlight, _) => MaterialApp(
        title: 'Patok',
        debugShowCheckedModeBanner: false,
        theme: PatokTheme.dark(sunlightMode: sunlight),
        home: const HomeScreen(),
      ),
    );
  }
}
