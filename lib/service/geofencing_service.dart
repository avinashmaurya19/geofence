import 'dart:io';

import 'package:flutter/services.dart';
import 'package:flutter_foreground_task/flutter_foreground_task.dart';
import 'package:geofencing_api/geofencing_api.dart';
import 'package:geofencing_service/service/regions_store.dart';
import 'package:permission_handler/permission_handler.dart';

import '../models/command_data.dart';
import '../models/geofence_state.dart';
import 'geofencing_service_handler.dart';

typedef GeofenceStateChanged = void Function(GeofenceState state);

class GeofencingService {
  GeofencingService._();

  static final GeofencingService instance = GeofencingService._();

  // ------------- Service API -------------
  Future<void> _requestPlatformPermissions() async {
    // Android 13+, you need to allow notification permission to display foreground service notification.
    //
    // iOS: If you need notification, ask for permission.
    final NotificationPermission notificationPermission =
        await FlutterForegroundTask.checkNotificationPermission();
    if (notificationPermission != NotificationPermission.granted) {
      await FlutterForegroundTask.requestNotificationPermission();
    }

    if (Platform.isAndroid) {
      // Android 12+, there are restrictions on starting a foreground service.
      //
      // To restart the service on device reboot or unexpected problem, you need to allow below permission.
      if (!await FlutterForegroundTask.isIgnoringBatteryOptimizations) {
        // This function requires `android.permission.REQUEST_IGNORE_BATTERY_OPTIMIZATIONS` permission.
        await FlutterForegroundTask.requestIgnoreBatteryOptimization();
      }

      // Use this utility only if you provide services that require long-term survival,
      // such as exact alarm service, healthcare service, or Bluetooth communication.
      //
      // This utility requires the "android.permission.SCHEDULE_EXACT_ALARM" permission.
      // Using this permission may make app distribution difficult due to Google policy.
      if (!await FlutterForegroundTask.canScheduleExactAlarms) {
        // When you call this function, will be gone to the settings page.
        // So you need to explain to the user why set it.
        await FlutterForegroundTask.openAlarmsAndRemindersSettings();
      }
    }
  }

  Future<bool> _openLocationSettings() async {
    if (Platform.isAndroid) {
      try {
        const platform = MethodChannel('geofencing_service/location_settings');
        final bool opened = await platform.invokeMethod('openLocationSettings');
        return opened;
      } catch (e) {
        // Fallback to app settings if platform channel fails
        return await openAppSettings();
      }
    } else if (Platform.isIOS) {
      // iOS: Open app settings where user can enable location
      return await openAppSettings();
    }
    return false;
  }

  Future<void> _requestLocationPermission() async {
    // First, check and request location permission using permission_handler
    PermissionStatus status = await Permission.location.status;

    // If permission is not granted, request it first
    if (!status.isGranted) {
      if (status.isDenied) {
        // Request location permission - show system dialog
        status = await Permission.location.request();
      }

      // If still denied after request, open settings
      if (status.isDenied) {
        // Check if location services are disabled
        if (!await Geofencing.instance.isLocationServicesEnabled) {
          // Open location settings to enable location services
          final bool opened = await _openLocationSettings();
          if (!opened) {
            throw Exception(
                'Location services are disabled. Please enable location services in settings.');
          }
          // Wait a bit for user to enable location
          await Future.delayed(const Duration(seconds: 1));
        } else {
          // Location services enabled but permission denied - open app settings
          final bool opened = await openAppSettings();
          if (!opened) {
            throw Exception(
                'Location permission is denied. Please enable it in app settings.');
          }
          throw Exception(
              'Location permission is denied. Please enable it in app settings.');
        }
        return;
      }

      // If permanently denied, open app settings
      if (status.isPermanentlyDenied) {
        final bool opened = await openAppSettings();
        if (!opened) {
          throw Exception(
              'Location permission is permanently denied. Please enable it in app settings.');
        }
        throw Exception(
            'Location permission is permanently denied. Please enable it in app settings.');
      }
    }

    // Check if location services are enabled (after permission is granted)
    if (!await Geofencing.instance.isLocationServicesEnabled) {
      // Open location settings to enable location services
      final bool opened = await _openLocationSettings();
      if (!opened) {
        throw Exception(
            'Location services are disabled. Please enable location services in settings.');
      }
      // Wait a bit for user to enable location
      await Future.delayed(const Duration(seconds: 1));

      // Check again after opening settings
      if (!await Geofencing.instance.isLocationServicesEnabled) {
        throw Exception(
            'Location services are still disabled. Please enable location services.');
      }
    }

    // For Android, we need background location permission for geofencing
    if (Platform.isAndroid) {
      // Request background location permission
      PermissionStatus backgroundStatus =
          await Permission.locationAlways.status;

      // If not granted, request it first
      if (!backgroundStatus.isGranted) {
        if (backgroundStatus.isDenied) {
          // Request background location permission - show system dialog
          backgroundStatus = await Permission.locationAlways.request();
        }

        // If still denied after request, open settings
        if (backgroundStatus.isDenied) {
          final bool opened = await openAppSettings();
          if (!opened) {
            throw Exception(
                'Background location permission is denied. Please enable it in app settings.');
          }
          throw Exception(
              'Background location permission is denied. Please enable it in app settings.');
        }

        // If permanently denied, open app settings
        if (backgroundStatus.isPermanentlyDenied) {
          final bool opened = await openAppSettings();
          if (!opened) {
            throw Exception(
                'Background location permission is permanently denied. Please enable it in app settings.');
          }
          throw Exception(
              'Background location permission is permanently denied. Please enable it in app settings.');
        }
      }

      // Verify we have background location permission
      if (!backgroundStatus.isGranted) {
        throw Exception(
            'To start geofencing service, you must grant background location permission.');
      }
    }
  }

  void init() {
    FlutterForegroundTask.initCommunicationPort();
    FlutterForegroundTask.addTaskDataCallback(_onReceiveTaskData);
    FlutterForegroundTask.init(
      androidNotificationOptions: AndroidNotificationOptions(
        channelId: 'geofencing_service',
        channelName: 'Geofencing Service',
      ),
      iosNotificationOptions: const IOSNotificationOptions(
        showNotification: false,
        playSound: false,
      ),
      foregroundTaskOptions: ForegroundTaskOptions(
        eventAction: ForegroundTaskEventAction.nothing(),
        autoRunOnBoot: true,
        autoRunOnMyPackageReplaced: true,
        allowWakeLock: true,
        allowWifiLock: true,
      ),
    );
  }

  Future<void> start({Set<GeofenceRegion> regions = const {}}) async {
    await _requestPlatformPermissions();
    await _requestLocationPermission();

    // Clear existing regions before adding new ones
    await RegionsStore.instance.clearRegions();

    for (final GeofenceRegion region in regions) {
      await RegionsStore.instance.saveRegion(region);
    }

    final ServiceRequestResult result =
        await FlutterForegroundTask.startService(
      serviceId: 400,
      notificationTitle: 'Geofencing Service is running',
      notificationText: '',
      callback: startGeofencingService,
    );

    if (result is ServiceRequestFailure) {
      throw result.error;
    }
  }

  Future<void> stop() async {
    await RegionsStore.instance.clearRegions();

    final ServiceRequestResult result =
        await FlutterForegroundTask.stopService();

    if (result is ServiceRequestFailure) {
      throw result.error;
    }
  }

  Future<bool> get isRunningService => FlutterForegroundTask.isRunningService;

  // ------------- Service callback -------------
  final List<GeofenceStateChanged> _callbacks = [];

  void _onReceiveTaskData(Object data) {
    if (data is! Map<String, dynamic>) {
      return;
    }

    final GeofenceState geofenceState = GeofenceState.fromJson(data);
    for (final GeofenceStateChanged callback in _callbacks.toList()) {
      callback(geofenceState);
    }
  }

  void addGeofenceStateChangedCallback(GeofenceStateChanged callback) {
    if (!_callbacks.contains(callback)) {
      _callbacks.add(callback);
    }
  }

  void removeGeofenceStateChangedCallback(GeofenceStateChanged callback) {
    _callbacks.remove(callback);
  }

  // ------------- Service function -------------
  void sendCommandData(CommandData commandData) {
    FlutterForegroundTask.sendDataToTask(commandData.toJson());
  }

  void addRegion(GeofenceRegion region) async {
    await RegionsStore.instance.saveRegion(region);

    final CommandData commandData =
        CommandData(command: Command.addRegion, data: region.toJson());
    sendCommandData(commandData);
  }

  void removeRegionById(String id) async {
    await RegionsStore.instance.removeRegionById(id);

    final CommandData commandData =
        CommandData(command: Command.removeRegionById, data: id);
    sendCommandData(commandData);
  }

  void clearRegions() async {
    await RegionsStore.instance.clearRegions();

    const CommandData commandData = CommandData(command: Command.clearRegions);
    sendCommandData(commandData);
  }
}
