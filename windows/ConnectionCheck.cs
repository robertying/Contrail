using System;
using System.Diagnostics;
using System.Net;
using System.Net.Http;
using System.Threading.Tasks;

namespace Contrail;

/// Checks that traffic actually gets through the server: fetches https://www.google.com/generate_204
/// (an empty page with status 204) through Contrail's local port. That address goes through the server
/// in every routing mode (it's never on a China list and always on the GFW List), and HTTPS makes it
/// an end-to-end check, not just the first hop.
static class ConnectionCheck {
    const string Url = "https://www.google.com/generate_204";

    /// The round trip in milliseconds, or null if the server can't be reached. Tries twice, so one
    /// dropped connection doesn't count as a failure.
    public static async Task<int?> Run(int port) {
        using var http = new HttpClient(new HttpClientHandler { Proxy = new WebProxy($"http://127.0.0.1:{port}"), UseProxy = true }) {
            Timeout = TimeSpan.FromSeconds(10),
        };
        for (int attempt = 1; attempt <= 2; attempt++) {
            var watch = Stopwatch.StartNew();
            try {
                using var response = await http.GetAsync(Url);
                if (response.StatusCode == HttpStatusCode.NoContent) return Math.Max(1, (int)watch.ElapsedMilliseconds);
            } catch (Exception e) when (e is HttpRequestException or TaskCanceledException) {
                if (attempt == 2) Log.Write($"connection check failed: {e.Message}");
            }
        }
        return null;
    }
}
