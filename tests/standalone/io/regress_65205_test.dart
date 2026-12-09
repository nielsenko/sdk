// Copyright (c) 2026, the Dart project authors.  Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE file.

// Regression test for https://github.com/dart-lang/sdk/issues/65205:
// Windows bugchecks when a process exits with a DisconnectEx pending on an
// AF_UNIX socket. Such a DisconnectEx stays pending, and keeps the socket's
// handle open, until the peer closes. So this checks that destroying either
// end of a connection closes its handle while the other end is still open,
// and that closing with a write still in flight delivers all of the data.

import 'dart:async';
import 'dart:ffi';
import 'dart:io';
import 'dart:typed_data';

import 'package:expect/expect.dart';
import 'package:ffi/ffi.dart';
import 'package:path/path.dart' as p;

import 'test_utils.dart' show withTempDir;

typedef HANDLE = Pointer<Void>;

const _processHandleInformation = 51;
const _objectTypeInformation = 2;
const _statusSuccess = 0;
const _statusInfoLengthMismatch = 0xC0000004;

final class _ProcessHandleTableEntryInfo extends Struct {
  external HANDLE handleValue;

  @IntPtr()
  external int handleCount;

  @IntPtr()
  external int pointerCount;

  @Uint32()
  external int grantedAccess;

  @Uint32()
  external int objectTypeIndex;

  @Uint32()
  external int handleAttributes;

  @Uint32()
  external int reserved;
}

final class _ProcessHandleSnapshotInformation extends Struct {
  @IntPtr()
  external int numberOfHandles;

  @IntPtr()
  external int reserved;
}

final class _UnicodeString extends Struct {
  @Uint16()
  external int length;

  @Uint16()
  external int maximumLength;

  external Pointer<Utf16> buffer;
}

final class _PublicObjectTypeInformation extends Struct {
  external _UnicodeString typeName;

  @Array(22)
  external Array<Int32> reserved;
}

@Native<HANDLE Function()>(isLeaf: true)
external HANDLE GetCurrentProcess();

@Native<
  Uint32 Function(HANDLE, Uint32, Pointer<Uint8>, Uint32, Pointer<Uint32>)
>(isLeaf: true)
external int NtQueryInformationProcess(
  HANDLE processHandle,
  int processInformationClass,
  Pointer<Uint8> processInformation,
  int processInformationLength,
  Pointer<Uint32> returnLength,
);

@Native<
  Uint32 Function(HANDLE, Uint32, Pointer<Uint8>, Uint32, Pointer<Uint32>)
>(isLeaf: true)
external int NtQueryObject(
  HANDLE handle,
  int objectInformationClass,
  Pointer<Uint8> objectInformation,
  int objectInformationLength,
  Pointer<Uint32> returnLength,
);

/// The values of this process's handles to File objects, sockets included.
Set<int> openFileHandles() {
  var bufferSize = 64 * 1024;
  final returnLength = Uint32List(1);
  late Uint8List buffer;
  while (true) {
    buffer = Uint8List(bufferSize);
    final status = NtQueryInformationProcess(
      GetCurrentProcess(),
      _processHandleInformation,
      buffer.address,
      buffer.length,
      returnLength.address,
    );
    if (status == _statusSuccess) break;
    Expect.equals(_statusInfoLengthMismatch, status);
    bufferSize = returnLength[0] + 4096;
  }

  final header = Struct.create<_ProcessHandleSnapshotInformation>(buffer);
  final headerSize = sizeOf<_ProcessHandleSnapshotInformation>();
  final entrySize = sizeOf<_ProcessHandleTableEntryInfo>();
  // Native memory, because the type name points into it.
  const typeBufferSize = 1024;
  final typeBuffer = calloc<Uint8>(typeBufferSize);
  final typeLength = calloc<Uint32>();
  final handles = <int>{};
  try {
    for (var i = 0; i < header.numberOfHandles; i++) {
      final entry = Struct.create<_ProcessHandleTableEntryInfo>(
        buffer,
        headerSize + i * entrySize,
      );
      if (NtQueryObject(
            entry.handleValue,
            _objectTypeInformation,
            typeBuffer,
            typeBufferSize,
            typeLength,
          ) !=
          _statusSuccess) {
        continue;
      }
      final typeName = typeBuffer
          .cast<_PublicObjectTypeInformation>()
          .ref
          .typeName;
      final name = typeName.buffer.toDartString(
        length: typeName.length ~/ sizeOf<Uint16>(),
      );
      if (name == 'File') handles.add(entry.handleValue.address);
    }
  } finally {
    calloc.free(typeBuffer);
    calloc.free(typeLength);
  }
  return handles;
}

/// Polls [condition] for up to ten seconds and returns whether it came true.
Future<bool> eventually(bool Function() condition) async {
  final stopwatch = Stopwatch()..start();
  while (!condition()) {
    if (stopwatch.elapsed > const Duration(seconds: 10)) return false;
    await Future<void>.delayed(const Duration(milliseconds: 10));
  }
  return true;
}

Future<void> testDestroyWhilePeerIsOpen(
  Directory dir, {
  required bool destroyClient,
}) async {
  final handlesBeforeConnect = openFileHandles();
  final address = InternetAddress(
    p.join(dir.path, 'sock'),
    type: InternetAddressType.unix,
  );
  final server = await ServerSocket.bind(address, 0);
  final accepted = Completer<Socket>();
  server.listen(accepted.complete);
  final client = await Socket.connect(address, 0);
  final serverSide = await accepted.future;
  final (destroyed, peer) = destroyClient
      ? (client, serverSide)
      : (serverSide, client);

  // The peer keeps its end open, as in the issue: it never closes or
  // shuts down its write side.
  final peerGotData = Completer<void>();
  final peerGotEndOfStream = Completer<void>();
  peer.listen(
    (_) {
      if (!peerGotData.isCompleted) peerGotData.complete();
    },
    onError: (_) {},
    onDone: peerGotEndOfStream.complete,
  );
  destroyed.listen((_) {}, onError: (_) {});
  destroyed.add([42]);
  await peerGotData.future;

  final handlesBeforeDestroy = openFileHandles();
  try {
    destroyed.destroy();
    await peerGotEndOfStream.future;

    Expect.isTrue(
      await eventually(
        () => handlesBeforeDestroy.difference(openFileHandles()).isNotEmpty,
      ),
      'destroy() left the socket handle open while its peer was open '
      '(destroyClient: $destroyClient)',
    );
  } finally {
    // If the destroyed end still had a disconnect pending, closing the peer
    // completes it, so this process does not exit with one pending.
    peer.destroy();
    await server.close();
    await eventually(
      () => openFileHandles().difference(handlesBeforeConnect).isEmpty,
    );
  }
}

/// Fully closes the server end while its last write is still in flight, and
/// expects the client to receive all of the data.
Future<void> testCloseDeliversPendingWrite(InternetAddress address) async {
  const length = 4 * 1024 * 1024;
  final data = Uint8List(length);
  for (var i = 0; i < length; i++) {
    data[i] = i % 256;
  }

  final server = await ServerSocket.bind(address, 0);
  final accepted = Completer<Socket>();
  server.listen(accepted.complete);
  final client = await Socket.connect(address, server.port);
  final serverSide = await accepted.future;
  try {
    // With the client's end of stream read, closing the server end is a full
    // close.
    await client.close();
    await serverSide.drain<void>();
    serverSide.add(data);
    final serverClosed = serverSide.close();

    var received = 0;
    var mismatches = 0;
    final clientDone = Completer<void>();
    late StreamSubscription<Uint8List> subscription;
    subscription = client.listen(
      (chunk) {
        for (final byte in chunk) {
          if (byte != received % 256) mismatches++;
          received++;
        }
        // Reading slowly keeps the server's last write pending at its close.
        subscription.pause(
          Future<void>.delayed(const Duration(milliseconds: 1)),
        );
      },
      onError: clientDone.completeError,
      onDone: clientDone.complete,
    );
    await clientDone.future;
    await serverClosed;

    Expect.equals(length, received, 'bytes received over $address');
    Expect.equals(0, mismatches, 'bytes corrupted over $address');
  } finally {
    client.destroy();
    serverSide.destroy();
    await server.close();
  }
}

Future<void> main() async {
  if (!Platform.isWindows) return;
  for (final destroyClient in [true, false]) {
    await withTempDir('regress_65205', (Directory dir) async {
      await testDestroyWhilePeerIsOpen(dir, destroyClient: destroyClient);
    });
  }
  await testCloseDeliversPendingWrite(InternetAddress.loopbackIPv4);
  await withTempDir('regress_65205', (Directory dir) async {
    await testCloseDeliversPendingWrite(
      InternetAddress(p.join(dir.path, 'sock'), type: InternetAddressType.unix),
    );
  });
}
