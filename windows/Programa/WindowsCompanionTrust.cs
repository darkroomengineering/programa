using System.Runtime.InteropServices;
using System.Security.Cryptography;
using System.Security.Cryptography.X509Certificates;

namespace Darkroom.AppLink.Windows;

internal static class WindowsCompanionTrust
{
    private static readonly Guid GenericVerifyV2 = new("00AAC56B-CD44-11D0-8CC2-00C04FC295EE");

    internal static bool HasPinnedSignature(string path, CompanionDiscovery.DirectSigner[] pins)
    {
        if (pins.Length == 0) return false;

        var file = new WinTrustFile
        {
            Size = (uint)Marshal.SizeOf<WinTrustFile>(),
            Path = path,
        };
        var filePointer = Marshal.AllocHGlobal(Marshal.SizeOf<WinTrustFile>());
        Marshal.StructureToPtr(file, filePointer, false);
        var data = new WinTrustData
        {
            Size = (uint)Marshal.SizeOf<WinTrustData>(),
            UIChoice = 2,                   // WTD_UI_NONE
            UnionChoice = 1,                // WTD_CHOICE_FILE
            File = filePointer,
            StateAction = 1,                // WTD_STATEACTION_VERIFY
            ProviderFlags = 0x1000 | 0x2000, // cache-only retrieval and reject MD2/MD4
        };
        var action = GenericVerifyV2;
        try
        {
            if (WinVerifyTrust(new nint(-1), ref action, ref data) != 0) return false;
            var provider = WTHelperProvDataFromStateData(data.StateData);
            if (provider == 0) return false;
            var signer = WTHelperGetProvSignerFromChain(provider, 0, false, 0);
            if (signer == 0) return false;
            var chain = Marshal.PtrToStructure<SignerPrefix>(signer);
            if (chain.CertificateCount < 2 || chain.Certificates == 0) return false;
            var leaf = Marshal.PtrToStructure<CertificatePrefix>(chain.Certificates);
            if (leaf.Size < Marshal.SizeOf<CertificatePrefix>() || leaf.Certificate == 0) return false;
            var issuer = Marshal.PtrToStructure<CertificatePrefix>(chain.Certificates + checked((int)leaf.Size));
            if (issuer.Certificate == 0) return false;
            // Bind the verified publisher name to its issuing CA key. A renewed
            // publisher certificate keeps this identity while its leaf hash changes.
            using var leafCertificate = new X509Certificate2(leaf.Certificate);
            using var issuerCertificate = new X509Certificate2(issuer.Certificate);
            var subjectHash = Convert.ToHexString(SHA256.HashData(leafCertificate.SubjectName.RawData));
            var issuerHash = Convert.ToHexString(SHA256.HashData(issuerCertificate.PublicKey.ExportSubjectPublicKeyInfo()));
            return pins.Any(pin => string.Equals(pin.SubjectNameSha256, subjectHash, StringComparison.OrdinalIgnoreCase)
                && string.Equals(pin.IssuerPublicKeySha256, issuerHash, StringComparison.OrdinalIgnoreCase));
        }
        catch (CryptographicException) { return false; }
        finally
        {
            data.StateAction = 2; // WTD_STATEACTION_CLOSE
            _ = WinVerifyTrust(new nint(-1), ref action, ref data);
            Marshal.DestroyStructure<WinTrustFile>(filePointer);
            Marshal.FreeHGlobal(filePointer);
        }
    }

    [StructLayout(LayoutKind.Sequential, CharSet = CharSet.Unicode)]
    private struct WinTrustFile
    {
        internal uint Size;
        [MarshalAs(UnmanagedType.LPWStr)] internal string Path;
        internal nint FileHandle;
        internal nint KnownSubject;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct WinTrustData
    {
        internal uint Size;
        internal nint PolicyCallbackData;
        internal nint SipClientData;
        internal uint UIChoice;
        internal uint RevocationChecks;
        internal uint UnionChoice;
        internal nint File;
        internal uint StateAction;
        internal nint StateData;
        internal nint UrlReference;
        internal uint ProviderFlags;
        internal uint UIContext;
        internal nint SignatureSettings;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct SignerPrefix
    {
        internal uint Size;
        internal System.Runtime.InteropServices.ComTypes.FILETIME VerificationTime;
        internal uint CertificateCount;
        internal nint Certificates;
    }

    [StructLayout(LayoutKind.Sequential)]
    private struct CertificatePrefix
    {
        internal uint Size;
        internal nint Certificate;
    }

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern int WinVerifyTrust(nint window, ref Guid action, ref WinTrustData data);

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern nint WTHelperProvDataFromStateData(nint state);

    [DllImport("wintrust.dll", ExactSpelling = true)]
    private static extern nint WTHelperGetProvSignerFromChain(nint data, uint signerIndex,
        [MarshalAs(UnmanagedType.Bool)] bool counterSigner, uint counterSignerIndex);
}
