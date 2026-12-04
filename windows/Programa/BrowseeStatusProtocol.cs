using static Darkroom.AppLink.Windows.CompanionDiscovery;

namespace Programa;

internal static class BrowseeStatusProtocol
{
    internal static bool SupportsProbe(string? marker) => marker == "DarkroomAppLinkVersion=1";

    internal static async Task<OutsideAccess> ReadVerified(Stream stream, Func<bool> verify, CancellationToken cancellation)
    {
        if (cancellation.IsCancellationRequested || !verify() || cancellation.IsCancellationRequested)
            return OutsideAccess.Unknown;

        // The status request contains no credentials, identifiers or agent commands.
        await stream.WriteAsync("{\"browsee_app_link_status\":1}\n"u8.ToArray(), cancellation).ConfigureAwait(false);
        var response = new byte["disabled\n"u8.Length + 1];
        var length = 0;
        while (length < response.Length)
        {
            var count = await stream.ReadAsync(response.AsMemory(length), cancellation).ConfigureAwait(false);
            cancellation.ThrowIfCancellationRequested();
            if (count == 0)
            {
                var bytes = response.AsSpan(0, length);
                if (bytes.SequenceEqual("ready\n"u8)) return OutsideAccess.Enabled;
                if (bytes.SequenceEqual("disabled\n"u8)) return OutsideAccess.Disabled;
                break;
            }
            length += count;
        }
        return OutsideAccess.Unknown;
    }
}
