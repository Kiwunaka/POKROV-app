import 'package:flutter/widgets.dart';
import 'package:pokrov_app_shell/acquisition_links.dart';
import 'package:pokrov_app_shell/app_shell.dart';
import 'package:pokrov_core_domain/core_domain.dart';

Future<void> main() async {
  WidgetsFlutterBinding.ensureInitialized();
  final acquisitionLinks = PokrovAcquisitionLinks();
  final initialAcquisitionUri = await acquisitionLinks.start();
  final bootstrapper = AppFirstRuntimeBootstrapper();
  runApp(
    PokrovSeedApp(
      appContext: buildSeedAppContext(hostPlatform: HostPlatform.linux),
      bootstrapper: bootstrapper,
      initialAcquisitionUri: initialAcquisitionUri,
      acquisitionUriStream: acquisitionLinks.stream,
    ),
  );
}
