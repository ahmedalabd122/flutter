// Copyright 2014 The Flutter Authors. All rights reserved.
// Use of this source code is governed by a BSD-style license that can be
// found in the LICENSE file.

import 'dart:isolate';

import 'package:meta/meta.dart';
import 'package:package_config/package_config.dart';
import 'package:yaml/yaml.dart';

import '../base/common.dart';
import '../base/file_system.dart';
import '../base/logger.dart';
import '../base/platform.dart';
import '../context/tool_context.dart';

/// Whether to ignore [Isolate.packageConfigSync] and force the fallback
/// path in [currentPackageConfig].
@visibleForTesting
bool debugIgnorePackageConfigSync = false;

const String _fileScheme = 'file';

/// Loads the package configuration of the current isolate.
Future<PackageConfig> currentPackageConfig({required ToolContext toolContext}) async {
  final Uri? packageConfigUri = debugIgnorePackageConfigSync ? null : Isolate.packageConfigSync;
  if (packageConfigUri != null) {
    return loadPackageConfigUri(packageConfigUri);
  }

  final ToolContext(:FileSystem fs, :Logger logger, :Platform platform) = toolContext;
  final Directory cwd = fs.currentDirectory;
  File? packageConfigFile = findPackageConfigFile(cwd);

  if (packageConfigFile == null) {
    final Uri scriptUri = platform.script;
    if (scriptUri.scheme == _fileScheme) {
      final File scriptFile = fs.file(scriptUri);
      packageConfigFile = findPackageConfigFile(scriptFile.parent);
    }
  }

  if (packageConfigFile == null) {
    throwToolExit(
      'Failed to resolve package configuration.\n'
      'Isolate.packageConfigSync was null, and no .dart_tool/package_config.json '
      'could be found in the current working directory (${cwd.path}) or '
      'relative to the script (${platform.script}).\n'
      'Did you run "flutter pub get"?',
    );
  }

  return loadPackageConfigWithLogging(packageConfigFile, logger: logger);
}

/// Locates the `.dart_tool/package_config.json` relevant to [dir].
///
/// Searches [dir] and its parent directories. The search does not continue
/// above a directory that contains a `pubspec.yaml`, unless that package is
/// part of a pub workspace, because only the packages of a pub workspace share
/// the package config of a parent directory. A package config that is further
/// up belongs to another package, for example to one in the home directory.
///
/// Returns `null` if no package_config.json was found.
// TODO(sigurdm): Only call this once per run - and read in from BuildInfo.
File? findPackageConfigFile(Directory dir) {
  final FileSystem fileSystem = dir.fileSystem;
  Directory candidateDir = fileSystem.directory(fileSystem.path.normalize(dir.absolute.path));

  while (true) {
    final File candidatePackageConfigFile = candidateDir
        .childDirectory('.dart_tool')
        .childFile('package_config.json');
    if (candidatePackageConfigFile.existsSync()) {
      return candidatePackageConfigFile;
    }
    if (!_mayUsePackageConfigOfParent(candidateDir)) {
      return null;
    }
    final Directory parentDir = candidateDir.parent;
    if (fileSystem.path.equals(parentDir.path, candidateDir.path)) {
      return null;
    }
    candidateDir = parentDir;
  }
}

/// Whether the package config that applies to [dir] can be the one of a parent
/// directory.
///
/// This is `false` if [dir] is the root of a package that is not part of a pub
/// workspace. Such a package has its own package config, which does not exist
/// until "pub get" has run in [dir].
bool _mayUsePackageConfigOfParent(Directory dir) {
  final File pubspecFile = dir.childFile('pubspec.yaml');
  if (!pubspecFile.existsSync()) {
    return true;
  }
  // Pub requires `resolution: workspace` in each package of a workspace other
  // than the workspace root. It reads it from pubspec_overrides.yaml first.
  for (final file in <File>[dir.childFile('pubspec_overrides.yaml'), pubspecFile]) {
    if (!file.existsSync()) {
      continue;
    }
    final Object? yaml;
    try {
      yaml = loadYaml(file.readAsStringSync());
    } on YamlException {
      // An invalid file is reported by the code that needs its content.
      return true;
    } on FileSystemException {
      return true;
    }
    if (yaml is YamlMap && yaml.containsKey('resolution')) {
      return yaml['resolution'] == 'workspace';
    }
    if (yaml is! YamlMap && file == pubspecFile) {
      return true;
    }
  }
  return false;
}

/// Locates the `.dart_tool/package_config.json` relevant to [dir].
///
/// Like [findPackageConfigFile] but returns
/// `$dir/.dart_tool/package_config.json` if no package config could be found.
File findPackageConfigFileOrDefault(Directory dir) {
  return findPackageConfigFile(dir) ??
      dir.childDirectory('.dart_tool').childFile('package_config.json');
}

/// Load the package configuration from [file] or throws a [ToolExit]
/// if the operation would fail.
///
/// If [throwOnError] is false, in the event of an error an empty package
/// config is returned.
Future<PackageConfig> loadPackageConfigWithLogging(
  File file, {
  required Logger logger,
  bool throwOnError = true,
}) async {
  final FileSystem fileSystem = file.fileSystem;
  var didError = false;
  final PackageConfig result = await loadPackageConfigUri(
    file.absolute.uri,
    loader: (Uri uri) async {
      final File configFile = fileSystem.file(uri);
      if (!configFile.existsSync()) {
        return null;
      }
      return configFile.readAsBytes();
    },
    onError: (Object? error) {
      if (!throwOnError) {
        return;
      }
      logger.printTrace(error.toString());
      final String message;
      if (file.existsSync()) {
        message =
            'The package configuration file ${file.path} is invalid: $error\n'
            'Try running "flutter pub get" to regenerate it.';
      } else {
        var notFoundMessage = '${file.path} does not exist.';
        // The package config of a package is in its `.dart_tool` directory,
        // next to its pubspec.yaml.
        final Directory packageConfigDir = file.absolute.parent;
        final Directory packageDir = packageConfigDir.basename == '.dart_tool'
            ? packageConfigDir.parent
            : packageConfigDir;
        if (packageDir.childFile('pubspec.yaml').existsSync()) {
          notFoundMessage += '\nDid you run "flutter pub get" in this directory?';
        } else {
          notFoundMessage +=
              '\nDid you run this command from the same directory as your pubspec.yaml file?';
        }
        message = notFoundMessage;
      }
      logger.printError(message);
      didError = true;
    },
  );
  if (didError) {
    throwToolExit('');
  }
  return result;
}

extension PackageConfigWorkspaceExtension on PackageConfig {
  /// Converts a [fileUri] to a `package:` URI, finding the most specific
  /// package whose [Package.packageUriRoot] is a prefix of [fileUri].
  ///
  /// The default [PackageConfig.toPackageUri] may match an outer package first
  /// when pub workspace member packages are located under the workspace root
  /// package's `lib/` directory.
  Uri? toPackageUriForWorkspace(Uri fileUri) {
    if (fileUri.isScheme('package')) {
      return fileUri;
    }
    final path = fileUri.toString();
    Package? bestMatch;
    String? bestMatchRoot;

    for (final Package package in packages) {
      final rootPath = package.packageUriRoot.toString();
      final rootPathWithSlash = rootPath.endsWith('/') ? rootPath : '$rootPath/';
      if (path.startsWith(rootPathWithSlash)) {
        if (bestMatchRoot == null || rootPathWithSlash.length > bestMatchRoot.length) {
          bestMatch = package;
          bestMatchRoot = rootPathWithSlash;
        }
      }
    }

    if (bestMatch == null || bestMatchRoot == null) {
      return null;
    }

    final String rest = path.substring(bestMatchRoot.length);
    return Uri(scheme: 'package', path: '${bestMatch.name}/$rest');
  }
}
