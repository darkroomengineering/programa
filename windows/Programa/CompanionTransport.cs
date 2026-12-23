using System.Runtime.CompilerServices;
using System.Runtime.InteropServices;
using System.Text;

namespace Programa;

/// <summary>programa_companion.dll (core/crates/programa-companion): the Iroh endpoint the iPhone
/// dials. It admits the paired phone, or any phone while a pairing code is open, and hands each
/// request to <c>onRequest</c> on a worker thread; every request must be answered once with
/// <see cref="Respond"/>, or streamed with <see cref="Push"/> until <see cref="Finish"/>.</summary>
internal sealed partial class CompanionTransport : IDisposable
{
    private nint _handle;
    private GCHandle _self;
    private readonly Action<ulong, string, byte[]> _onRequest;

    private CompanionTransport(Action<ulong, string, byte[]> onRequest) => _onRequest = onRequest;

    /// <summary>Binds the endpoint with the app's secret key, or throws when it cannot.</summary>
    internal static unsafe CompanionTransport Start(byte[] secret, Action<ulong, string, byte[]> onRequest)
    {
        if (secret.Length != 32) throw new ArgumentException("The secret key is 32 bytes.", nameof(secret));
        var transport = new CompanionTransport(onRequest);
        transport._self = GCHandle.Alloc(transport);
        fixed (byte* key = secret)
            transport._handle = Native.programa_companion_start(key, &Received, GCHandle.ToIntPtr(transport._self));
        if (transport._handle == 0)
        {
            transport._self.Free();
            throw new InvalidOperationException("The iPhone connection did not start.");
        }
        return transport;
    }

    [UnmanagedCallersOnly(CallConvs = [typeof(CallConvCdecl)])]
    private static unsafe void Received(nint context, ulong request, byte* peer, nuint peerLength, byte* data, nuint length)
    {
        try
        {
            if (GCHandle.FromIntPtr(context).Target is not CompanionTransport transport) return;
            var id = Encoding.UTF8.GetString(peer, checked((int)peerLength));
            var bytes = new ReadOnlySpan<byte>(data, checked((int)length)).ToArray();
            transport._onRequest(request, id, bytes);
        }
        catch (Exception)
        {
            // An exception must not cross into the native caller; the request times out instead.
        }
    }

    /// <summary>Who may connect: the paired phone's id (null for none) and whether a pairing code is open.
    /// The phone that was paired until now is disconnected at once and told that it has no access.</summary>
    internal unsafe void SetPolicy(string? peer, bool invitation)
    {
        if (_handle == 0) return;
        var bytes = Encoding.UTF8.GetBytes(peer ?? "");
        fixed (byte* text = bytes) Native.programa_companion_set_policy(_handle, text, (nuint)bytes.Length, invitation);
    }

    internal unsafe void Respond(ulong request, byte[] answer)
    {
        if (_handle == 0) return;
        fixed (byte* data = answer) Native.programa_companion_respond(_handle, request, data, (nuint)answer.Length);
    }

    internal enum PushResult { Sent, Busy, Gone }

    /// <summary>Writes one frame to a request's open stream. Busy means the network is behind and the frame was
    /// dropped; Gone that the phone left, so the stream is over.</summary>
    internal unsafe PushResult Push(ulong request, byte[] frame)
    {
        if (_handle == 0) return PushResult.Gone;
        int status;
        fixed (byte* data = frame) status = Native.programa_companion_push(_handle, request, data, (nuint)frame.Length);
        return status switch { 0 => PushResult.Sent, 2 => PushResult.Busy, _ => PushResult.Gone };
    }

    /// <summary>Ends a request's stream once its frames are written, which closes its connection.</summary>
    internal void Finish(ulong request)
    {
        if (_handle != 0) Native.programa_companion_finish(_handle, request);
    }

    /// <summary>A relay-only endpoint ticket for the pairing code; blocks up to 12 seconds for the
    /// home relay, so call it off the UI thread. Null when no relay answered.</summary>
    internal string? Ticket()
    {
        if (_handle == 0 || Native.programa_companion_ticket(_handle, out var buffer) != 0) return null;
        return TakeText(buffer);
    }

    /// <summary>The QR code of <paramref name="text"/>: its side and one flag per module, row by row.</summary>
    internal static unsafe (int Width, bool[] Dark)? Qr(string text)
    {
        var bytes = Encoding.UTF8.GetBytes(text);
        CompanionBuffer buffer;
        fixed (byte* data = bytes)
            if (Native.programa_companion_qr(data, (nuint)bytes.Length, out buffer) != 0) return null;
        try
        {
            var span = new ReadOnlySpan<byte>((void*)buffer.Data, checked((int)buffer.Length));
            if (span.Length < 4) return null;
            var width = BitConverter.ToInt32(span[..4]);
            if (width <= 0 || span.Length != 4 + width * width) return null;
            var dark = new bool[width * width];
            for (var index = 0; index < dark.Length; index++) dark[index] = span[4 + index] != 0;
            return (width, dark);
        }
        finally { Native.programa_companion_buffer_free(buffer); }
    }

    private static unsafe string TakeText(CompanionBuffer buffer)
    {
        try { return Encoding.UTF8.GetString((byte*)buffer.Data, checked((int)buffer.Length)); }
        finally { Native.programa_companion_buffer_free(buffer); }
    }

    public void Dispose()
    {
        var handle = Interlocked.Exchange(ref _handle, 0);
        if (handle == 0) return;
        Native.programa_companion_close(handle);
        if (_self.IsAllocated) _self.Free();
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CompanionBuffer
    {
        public nint Data;
        public nuint Length;
        public nuint Capacity;
    }

    private static unsafe partial class Native
    {
        private const string Library = "programa_companion";

        [LibraryImport(Library)]
        internal static partial nint programa_companion_start(byte* secret, delegate* unmanaged[Cdecl]<nint, ulong, byte*, nuint, byte*, nuint, void> callback, nint context);
        [LibraryImport(Library)]
        internal static partial int programa_companion_set_policy(nint handle, byte* peer, nuint peerLength, [MarshalAs(UnmanagedType.U1)] bool invitation);
        [LibraryImport(Library)]
        internal static partial int programa_companion_respond(nint handle, ulong request, byte* data, nuint length);
        [LibraryImport(Library)]
        internal static partial int programa_companion_push(nint handle, ulong request, byte* data, nuint length);
        [LibraryImport(Library)]
        internal static partial int programa_companion_finish(nint handle, ulong request);
        [LibraryImport(Library)]
        internal static partial int programa_companion_ticket(nint handle, out CompanionBuffer result);
        [LibraryImport(Library)]
        internal static partial int programa_companion_qr(byte* text, nuint length, out CompanionBuffer result);
        [LibraryImport(Library)]
        internal static partial void programa_companion_buffer_free(CompanionBuffer buffer);
        [LibraryImport(Library)]
        internal static partial void programa_companion_close(nint handle);
    }
}
