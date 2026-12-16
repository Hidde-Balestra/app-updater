import 'dart:convert';

import 'package:app_updater/models/app_source_type.dart';
import 'package:app_updater/services/apk_installer_service.dart';
import 'package:app_updater/services/device_apps_service.dart';
import 'package:app_updater/services/fdroid_service.dart';
import 'package:app_updater/services/github_service.dart';
import 'package:app_updater/services/release_resolver.dart';
import 'package:app_updater/state/app_library.dart';
import 'package:flutter_test/flutter_test.dart';
import 'package:http/http.dart' as http;
import 'package:http/testing.dart';
import 'package:shared_preferences/shared_preferences.dart';

class _FakeApkInstallerService extends ApkInstallerService {
  final bool failInstall;
  _FakeApkInstallerService({this.failInstall = false});

  @override
  Future<String> downloadApk({
    required String url,
    required String fileName,
    void Function(int received, int? total)? onProgress,
  }) async {
    onProgress?.call(1, 1);
    return '/tmp/$fileName';
  }

  @override
  Future<String> sha256Of(String filePath) async => 'deadbeef';

  @override
  Future<void> installApk(String filePath) async {
    if (failInstall) throw Exception('install failed');
  }
}

class _FakeDeviceAppsService extends DeviceAppsService {
  final Map<String, String?> versions;
  final List<String> uninstallCalls = [];

  _FakeDeviceAppsService([Map<String, String?> versions = const {}])
    : versions = Map<String, String?>.of(versions);

  @override
  Future<String?> installedVersion(String packageName) async =>
      versions[packageName];

  @override
  Future<void> uninstallApp(String packageName) async {
    uninstallCalls.add(packageName);
  }
}

// Serves a successful release for "owner/has-release" and 404 for anything
// else, so one library can exercise both the "release found" and "no
// release found" paths without juggling two resolvers.
ReleaseResolver _resolverWith({required bool releaseAvailable}) {
  final client = MockClient((request) async {
    if (releaseAvailable) {
      return http.Response(
        jsonEncode({
          'tag_name': 'v1.0.0',
          'assets': [
            {
              'name': 'app.apk',
              'browser_download_url': 'https://x/app.apk',
              'size': 1,
            },
          ],
        }),
        200,
      );
    }
    return http.Response('', 404);
  });
  return ReleaseResolver(
    github: GithubService(client: client),
    fdroid: FdroidService(client: client),
  );
}

void main() {
  TestWidgetsFlutterBinding.ensureInitialized();

  setUp(() {
    SharedPreferences.setMockInitialValues({});
  });

  group('removeApp', () {
    test(
      'triggers a device uninstall for an app that is actually installed',
      () async {
        final deviceApps = _FakeDeviceAppsService({'com.example.app': '1.0.0'});
        final library = AppLibrary(
          resolver: _resolverWith(releaseAvailable: true),
          installer: _FakeApkInstallerService(),
          deviceApps: deviceApps,
        );
        final app = await library.addCustomApp(
          name: 'MijnApp',
          type: AppSourceType.github,
          source: 'owner/has-release',
          packageName: 'com.example.app',
        );
        await library.downloadAndInstall(app.id);

        await library.removeApp(app.id);

        expect(deviceApps.uninstallCalls, ['com.example.app']);
        expect(library.entries, isEmpty);
      },
    );

    test('does not trigger a device uninstall for an app that was never '
        'actually installed', () async {
      final deviceApps = _FakeDeviceAppsService();
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: true),
        installer: _FakeApkInstallerService(),
        deviceApps: deviceApps,
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/has-release',
        packageName: 'com.example.app',
      );

      await library.removeApp(app.id);

      expect(deviceApps.uninstallCalls, isEmpty);
      expect(library.entries, isEmpty);
    });

    test('untracks the app even without a package name', () async {
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: true),
        installer: _FakeApkInstallerService(),
        deviceApps: _FakeDeviceAppsService(),
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/has-release',
      );

      await library.removeApp(app.id);

      expect(library.entries, isEmpty);
    });
  });

  group('installIfMissingFromDevice', () {
    test('installs and keeps the entry when nothing is installed yet and a '
        'release is available', () async {
      final installer = _FakeApkInstallerService();
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: true),
        installer: installer,
        deviceApps: _FakeDeviceAppsService(),
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/has-release',
        packageName: 'com.example.app',
      );

      await library.installIfMissingFromDevice(app.id);

      expect(library.entries, hasLength(1));
      expect(library.entries.single.app.installedVersion, '1.0.0');
    });

    test('does nothing and keeps the entry when the app is already '
        'installed', () async {
      final installer = _FakeApkInstallerService();
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: true),
        installer: installer,
        deviceApps: _FakeDeviceAppsService({'com.example.app': '1.0.0'}),
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/has-release',
        packageName: 'com.example.app',
      );

      await library.installIfMissingFromDevice(app.id);

      expect(library.entries, hasLength(1));
    });

    test('removes the entry instead of leaving it tracked when no release '
        'could be found', () async {
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: false),
        installer: _FakeApkInstallerService(),
        deviceApps: _FakeDeviceAppsService(),
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/no-release',
        packageName: 'com.example.app',
      );

      await library.installIfMissingFromDevice(app.id);

      expect(library.entries, isEmpty);
    });

    test('removes the entry instead of leaving it tracked when the install '
        'itself fails', () async {
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: true),
        installer: _FakeApkInstallerService(failInstall: true),
        deviceApps: _FakeDeviceAppsService(),
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/has-release',
        packageName: 'com.example.app',
      );

      await library.installIfMissingFromDevice(app.id);

      expect(library.entries, isEmpty);
    });

    test('does nothing without a package name', () async {
      final library = AppLibrary(
        resolver: _resolverWith(releaseAvailable: true),
        installer: _FakeApkInstallerService(),
        deviceApps: _FakeDeviceAppsService(),
      );
      final app = await library.addCustomApp(
        name: 'MijnApp',
        type: AppSourceType.github,
        source: 'owner/has-release',
      );

      await library.installIfMissingFromDevice(app.id);

      expect(library.entries, hasLength(1));
      expect(library.entries.single.app.installedVersion, isNull);
    });
  });
}
