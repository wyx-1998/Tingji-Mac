using System.Diagnostics;
using NAudio.CoreAudioApi;
using NAudio.CoreAudioApi.Interfaces;
using NAudio.Wave;

namespace YajiMeeting;

public enum CaptureMode
{
    Both,
    System,
    Mic
}

/// <summary>
/// Thread-safe 16kHz mono float ring buffer (matches macOS AudioRingBuffer).
/// </summary>
internal sealed class AudioRingBuffer
{
    private readonly object _lock = new();
    private readonly float[] _buf;
    private int _head;
    private int _count;

    public AudioRingBuffer(int maxSeconds = 4, int sampleRate = 16000)
    {
        _buf = new float[maxSeconds * sampleRate];
    }

    public void Append(ReadOnlySpan<float> samples)
    {
        if (samples.IsEmpty) return;
        lock (_lock)
        {
            int cap = _buf.Length;
            if (samples.Length >= cap)
            {
                samples[^cap..].CopyTo(_buf);
                _head = 0;
                _count = cap;
                return;
            }
            int overflow = (_count + samples.Length) - cap;
            if (overflow > 0)
            {
                _head = (_head + overflow) % cap;
                _count -= overflow;
            }
            int tail = (_head + _count) % cap;
            int first = Math.Min(samples.Length, cap - tail);
            samples[..first].CopyTo(_buf.AsSpan(tail, first));
            int rest = samples.Length - first;
            if (rest > 0)
            {
                samples[first..].CopyTo(_buf.AsSpan(0, rest));
            }
            _count += samples.Length;
        }
    }

    public int Pop(Span<float> dest)
    {
        lock (_lock)
        {
            int n = Math.Min(dest.Length, _count);
            if (n == 0) return 0;
            int cap = _buf.Length;
            int first = Math.Min(n, cap - _head);
            _buf.AsSpan(_head, first).CopyTo(dest[..first]);
            int rest = n - first;
            if (rest > 0)
            {
                _buf.AsSpan(0, rest).CopyTo(dest[first..n]);
            }
            _head = (_head + n) % cap;
            _count -= n;
            return n;
        }
    }

    public void Clear()
    {
        lock (_lock)
        {
            _head = 0;
            _count = 0;
        }
    }
}

/// <summary>
/// Native Windows dual-channel WASAPI audio capturer:
/// - System playback audio via WasapiLoopbackCapture (zero driver / zero screen permission required)
/// - Microphone input via WasapiCapture
/// - Fixed 100ms 16kHz Int16 mono PCM mixer + live peak meters
/// - IMMNotificationClient listener for Bluetooth A2DP/HFP & default device hot-swap recovery
/// </summary>
public sealed class NativeAudioCapturer : IMMNotificationClient, IDisposable
{
    private const int TargetRate = 16000;
    private const int ChunkSamples = 1600; // 100ms @ 16kHz

    private readonly object _stateLock = new();
    private readonly AudioRingBuffer _sysRing = new();
    private readonly AudioRingBuffer _micRing = new();

    private MMDeviceEnumerator? _enumerator;
    private WasapiLoopbackCapture? _sysCapture;
    private WasapiCapture? _micCapture;
    private System.Threading.Timer? _mixTimer;
    private System.Threading.Timer? _rebindTimer;

    private CaptureMode _mode = CaptureMode.Both;
    private volatile bool _isRunning;
    private int _generation;

    private Action<byte[], float, float>? _onChunk;
    private Action<string, bool>? _onError;

    public static CaptureMode ParseMode(string? raw) =>
        (raw ?? "both").ToLowerInvariant() switch
        {
            "system" => CaptureMode.System,
            "mic" => CaptureMode.Mic,
            _ => CaptureMode.Both
        };

    public static string ModeToWire(CaptureMode mode) =>
        mode switch
        {
            CaptureMode.System => "system",
            CaptureMode.Mic => "mic",
            _ => "both"
        };

    public void Start(
        CaptureMode mode,
        Action<byte[], float, float> onChunk,
        Action<string, bool> onError,
        Action onStarted)
    {
        Stop();

        int gen;
        lock (_stateLock)
        {
            _generation += 1;
            gen = _generation;
            _mode = mode;
            _onChunk = onChunk;
            _onError = onError;
            _sysRing.Clear();
            _micRing.Clear();
        }

        _ = Task.Run(() =>
        {
            try
            {
                lock (_stateLock)
                {
                    if (_generation != gen) return;
                    StartStreamsLocked(mode);
                    EnsureDeviceWatcherLocked();
                    _isRunning = true;
                    _mixTimer = new System.Threading.Timer(_ => MixTick(gen), null, 100, 100);
                }
                onStarted();
            }
            catch (Exception ex)
            {
                bool stale;
                lock (_stateLock)
                {
                    stale = _generation != gen;
                }
                if (stale) return;
                Stop();

                bool isMicAccessDenied =
                    (mode is CaptureMode.Both or CaptureMode.Mic)
                    && (ex.HResult == unchecked((int)0x80070005)
                        || ex.Message.Contains("Access is denied", StringComparison.OrdinalIgnoreCase)
                        || ex.Message.Contains("E_ACCESSDENIED", StringComparison.OrdinalIgnoreCase));

                if (isMicAccessDenied)
                {
                    onError("Windows 麦克风隐私权限未开启，请点击右侧按钮前往「设置 → 隐私和安全性 → 麦克风」允许桌面应用访问后重试", true);
                }
                else
                {
                    onError($"WASAPI 音频采集启动失败：{ex.Message}", false);
                }
            }
        });
    }

    public void Stop()
    {
        lock (_stateLock)
        {
            _generation += 1;
            _isRunning = false;
            _onChunk = null;
            _onError = null;

            _rebindTimer?.Dispose();
            _rebindTimer = null;

            _mixTimer?.Dispose();
            _mixTimer = null;

            StopStreamsLocked();
            _sysRing.Clear();
            _micRing.Clear();
        }
    }

    public static void OpenAudioPrivacySettings()
    {
        try
        {
            Process.Start(new ProcessStartInfo("ms-settings:privacy-microphone") { UseShellExecute = true });
        }
        catch { }
    }

    private void StartStreamsLocked(CaptureMode mode)
    {
        StopStreamsLocked();

        if (mode is CaptureMode.Both or CaptureMode.System)
        {
            using var enumerator = new MMDeviceEnumerator();
            var renderDev = enumerator.GetDefaultAudioEndpoint(DataFlow.Render, Role.Multimedia);
            var loop = new WasapiLoopbackCapture(renderDev);
            var fmt = loop.WaveFormat;
            loop.DataAvailable += (_, e) =>
            {
                if (!_isRunning || e.BytesRecorded <= 0) return;
                var mono = ConvertToMonoFloat(e.Buffer, e.BytesRecorded, fmt);
                if (mono.Length > 0)
                {
                    var resampled = ResampleTo16k(mono, fmt.SampleRate);
                    _sysRing.Append(resampled);
                }
            };
            loop.RecordingStopped += (_, e) =>
            {
                if (_isRunning && e.Exception != null)
                {
                    ScheduleRebind();
                }
            };
            loop.StartRecording();
            _sysCapture = loop;
        }

        if (mode is CaptureMode.Both or CaptureMode.Mic)
        {
            using var enumerator = new MMDeviceEnumerator();
            var micDev = enumerator.GetDefaultAudioEndpoint(DataFlow.Capture, Role.Communications);
            var mic = new WasapiCapture(micDev);
            var fmt = mic.WaveFormat;
            mic.DataAvailable += (_, e) =>
            {
                if (!_isRunning || e.BytesRecorded <= 0) return;
                var mono = ConvertToMonoFloat(e.Buffer, e.BytesRecorded, fmt);
                if (mono.Length > 0)
                {
                    var resampled = ResampleTo16k(mono, fmt.SampleRate);
                    _micRing.Append(resampled);
                }
            };
            mic.RecordingStopped += (_, e) =>
            {
                if (_isRunning && e.Exception != null)
                {
                    ScheduleRebind();
                }
            };
            mic.StartRecording();
            _micCapture = mic;
        }
    }

    private void StopStreamsLocked()
    {
        if (_sysCapture != null)
        {
            try { _sysCapture.StopRecording(); } catch { }
            try { _sysCapture.Dispose(); } catch { }
            _sysCapture = null;
        }
        if (_micCapture != null)
        {
            try { _micCapture.StopRecording(); } catch { }
            try { _micCapture.Dispose(); } catch { }
            _micCapture = null;
        }
    }

    private void EnsureDeviceWatcherLocked()
    {
        if (_enumerator != null) return;
        try
        {
            _enumerator = new MMDeviceEnumerator();
            _enumerator.RegisterEndpointNotificationCallback(this);
        }
        catch
        {
            _enumerator = null;
        }
    }

    private void ScheduleRebind()
    {
        lock (_stateLock)
        {
            if (!_isRunning) return;
            int expectedGen = _generation;
            _rebindTimer?.Dispose();
            _rebindTimer = new System.Threading.Timer(_ =>
            {
                lock (_stateLock)
                {
                    if (!_isRunning || _generation != expectedGen) return;
                    try
                    {
                        StartStreamsLocked(_mode);
                    }
                    catch (Exception ex)
                    {
                        var cb = _onError;
                        cb?.Invoke($"音频设备切换后重连失败：{ex.Message}", false);
                    }
                }
            }, null, 500, Timeout.Infinite);
        }
    }

    private void MixTick(int expectedGen)
    {
        Action<byte[], float, float>? cb;
        CaptureMode mode;
        lock (_stateLock)
        {
            if (!_isRunning || _generation != expectedGen) return;
            cb = _onChunk;
            mode = _mode;
        }
        if (cb == null) return;

        Span<float> sysBuf = stackalloc float[ChunkSamples];
        Span<float> micBuf = stackalloc float[ChunkSamples];
        sysBuf.Clear();
        micBuf.Clear();

        if (mode is CaptureMode.Both or CaptureMode.System)
        {
            _sysRing.Pop(sysBuf);
        }
        if (mode is CaptureMode.Both or CaptureMode.Mic)
        {
            _micRing.Pop(micBuf);
        }

        float sysPeak = 0f;
        float micPeak = 0f;
        var pcmBytes = new byte[ChunkSamples * 2];

        for (int i = 0; i < ChunkSamples; i++)
        {
            float s = sysBuf[i];
            float m = micBuf[i];
            float asv = MathF.Abs(s);
            float amv = MathF.Abs(m);
            if (asv > sysPeak) sysPeak = asv;
            if (amv > micPeak) micPeak = amv;

            float mixed = mode switch
            {
                CaptureMode.System => s,
                CaptureMode.Mic => m,
                _ => MathF.Tanh((s + m) * 0.95f)
            };

            float clamped = Math.Clamp(mixed, -1.0f, 1.0f);
            short sample = (short)MathF.Round(clamped * 32767f);
            pcmBytes[i * 2] = (byte)(sample & 0xFF);
            pcmBytes[i * 2 + 1] = (byte)((sample >> 8) & 0xFF);
        }

        cb(pcmBytes, Math.Min(1f, sysPeak), Math.Min(1f, micPeak));
    }

    private static float[] ConvertToMonoFloat(byte[] buffer, int bytesRecorded, WaveFormat fmt)
    {
        int channels = Math.Max(1, fmt.Channels);
        int bytesPerSample = Math.Max(1, fmt.BitsPerSample / 8);
        int frameSize = channels * bytesPerSample;
        int frames = bytesRecorded / frameSize;
        if (frames <= 0) return Array.Empty<float>();

        bool isFloat = fmt.Encoding == WaveFormatEncoding.IeeeFloat;
        if (fmt is WaveFormatExtensible ext)
        {
            // KSDATAFORMAT_SUBTYPE_IEEE_FLOAT = {00000003-0000-0010-8000-00aa00389b71}
            isFloat = ext.SubFormat == new Guid("00000003-0000-0010-8000-00aa00389b71");
        }

        var mono = new float[frames];
        float invCh = 1.0f / channels;

        for (int f = 0; f < frames; f++)
        {
            int frameOffset = f * frameSize;
            float sum = 0f;
            for (int c = 0; c < channels; c++)
            {
                int off = frameOffset + c * bytesPerSample;
                float v;
                if (isFloat && bytesPerSample == 4)
                {
                    v = BitConverter.ToSingle(buffer, off);
                }
                else if (bytesPerSample == 2)
                {
                    v = BitConverter.ToInt16(buffer, off) / 32768f;
                }
                else if (bytesPerSample == 3)
                {
                    int raw = buffer[off] | (buffer[off + 1] << 8) | ((sbyte)buffer[off + 2] << 16);
                    v = raw / 8388608f;
                }
                else if (bytesPerSample == 4)
                {
                    v = BitConverter.ToInt32(buffer, off) / 2147483648f;
                }
                else
                {
                    v = 0f;
                }
                sum += v;
            }
            mono[f] = sum * invCh;
        }
        return mono;
    }

    private static float[] ResampleTo16k(float[] input, int srcRate)
    {
        if (input.Length == 0 || srcRate <= 0 || srcRate == TargetRate) return input;
        double ratio = (double)srcRate / TargetRate;
        int outLen = Math.Max(1, (int)(input.Length / ratio));
        var output = new float[outLen];
        int last = input.Length - 1;
        for (int i = 0; i < outLen; i++)
        {
            double pos = i * ratio;
            int idx = (int)pos;
            float frac = (float)(pos - idx);
            float s0 = input[Math.Min(idx, last)];
            float s1 = input[Math.Min(idx + 1, last)];
            output[i] = s0 + (s1 - s0) * frac;
        }
        return output;
    }

    // --- IMMNotificationClient (Bluetooth / USB headset hot-swap) ---

    public void OnDefaultDeviceChanged(DataFlow flow, Role role, string defaultDeviceId)
    {
        if (!_isRunning) return;
        bool relevant =
            (flow == DataFlow.Render && (_mode is CaptureMode.Both or CaptureMode.System))
            || (flow == DataFlow.Capture && (_mode is CaptureMode.Both or CaptureMode.Mic));
        if (relevant)
        {
            ScheduleRebind();
        }
    }

    public void OnDeviceStateChanged(string deviceId, DeviceState newState)
    {
        if (_isRunning && newState is DeviceState.Unplugged or DeviceState.Disabled or DeviceState.NotPresent)
        {
            ScheduleRebind();
        }
    }

    public void OnDeviceAdded(string pwstrDeviceId) { }
    public void OnDeviceRemoved(string deviceId) { }
    public void OnPropertyValueChanged(string pwstrDeviceId, PropertyKey key) { }

    public void Dispose()
    {
        Stop();
        lock (_stateLock)
        {
            if (_enumerator != null)
            {
                try { _enumerator.UnregisterEndpointNotificationCallback(this); } catch { }
                try { _enumerator.Dispose(); } catch { }
                _enumerator = null;
            }
        }
    }
}
