using System.IO;
using System.Text.Json;

namespace YajiMeeting;

public enum WidgetPlacementMode
{
    Desktop,
    Floating
}

public sealed class AppSettings
{
    public double? WidgetX { get; set; }
    public double? WidgetY { get; set; }
    public string PlacementMode { get; set; } = "desktop";
    public string? ProjectDir { get; set; }

    private static string SettingsPath =>
        Path.Combine(
            Environment.GetFolderPath(Environment.SpecialFolder.LocalApplicationData),
            "YajiMeeting",
            "settings.json"
        );

    public WidgetPlacementMode GetPlacementMode() =>
        string.Equals(PlacementMode, "floating", StringComparison.OrdinalIgnoreCase)
            ? WidgetPlacementMode.Floating
            : WidgetPlacementMode.Desktop;

    public void SetPlacementMode(WidgetPlacementMode mode)
    {
        PlacementMode = mode == WidgetPlacementMode.Floating ? "floating" : "desktop";
    }

    public static AppSettings Load()
    {
        try
        {
            var path = SettingsPath;
            if (File.Exists(path))
            {
                var json = File.ReadAllText(path);
                var parsed = JsonSerializer.Deserialize<AppSettings>(json);
                if (parsed != null) return parsed;
            }
        }
        catch
        {
            // Fall back to defaults on corrupt settings
        }
        return new AppSettings();
    }

    public void Save()
    {
        try
        {
            var path = SettingsPath;
            var dir = Path.GetDirectoryName(path);
            if (!string.IsNullOrEmpty(dir)) Directory.CreateDirectory(dir);
            var json = JsonSerializer.Serialize(this, new JsonSerializerOptions { WriteIndented = true });
            var tmp = path + ".tmp";
            File.WriteAllText(tmp, json);
            File.Move(tmp, path, overwrite: true);
        }
        catch
        {
            // Ignore non-fatal persistence errors
        }
    }
}
