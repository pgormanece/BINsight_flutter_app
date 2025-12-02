# BINsight Flutter App

A Flutter application for monitoring inventory bins using Bluetooth-connected ESP32 sensors.

## Features

- Real-time inventory tracking across 8 channels
- Bluetooth Low Energy (BLE) connectivity to BINsight Hub
- Inventory change detection and tracking
- Per-bin calibration with wizard interface
- Debug scanning tools

## Requirements

- Flutter SDK
- Android device with Bluetooth LE support (Android 12+)
- BINsight Hub (ESP32-based hardware)

## Permissions

The app requires the following Android permissions:
- `BLUETOOTH_SCAN` - To scan for BLE devices
- `BLUETOOTH_CONNECT` - To connect to BLE devices
- `ACCESS_FINE_LOCATION` - Required for Bluetooth scanning on some Android versions

## Getting Started

1. Install dependencies:
   ```bash
   flutter pub get
   ```

2. Run the app:
   ```bash
   flutter run
   ```

3. Grant Bluetooth permissions when prompted

4. Press "Connect" to scan for and connect to your BINsight Hub

## Version

Current version: 3.0.0
