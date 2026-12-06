// UltraStar Deluxe - Karaoke Game
// SPDX-License-Identifier: GPL-2.0-or-later

unit UAudioInput_SDL;

interface

{$IFDEF FPC}
  {$MODE Delphi}
{$ENDIF}

{$I ../switches.inc}

uses
  Classes,
  SysUtils,
  UMusic;

implementation

uses
  sdl2,
  ctypes,
  UMediaCore_SDL,
  math,
  UIni,
  ULog,
  URecord;

type
  TAudioInput_SDL = class(TAudioInputBase)
    private
      Initialized: boolean;
      function EnumDevices(): boolean;
    public
      function GetName: string; override;
      function InitializeRecord: boolean; override;
      function FinalizeRecord: boolean; override;
  end;

  TSDLInputDevice = class(TAudioInputDevice)
    private
      DevID:   TSDL_AudioDeviceID;
      UseName: boolean;
    public
      function Start(): boolean; override;
      function Stop():  boolean; override;

      function GetVolume(): single;        override;
      procedure SetVolume(Volume: single); override;
  end;

procedure MicrophoneCallback(inputDevice: TSDLInputDevice; input: pointer; len: cint); cdecl;
begin
  AudioInputProcessor.HandleMicrophoneData(input, len, inputDevice);
end;

function TSDLInputDevice.Start(): boolean;
var
  devName: PChar;
  spec:    TSDL_AudioSpec;
begin
  Result := false;

  if DevID <= 0 then
  begin
    FillChar(spec, SizeOf(spec), 0);
    with spec do
    begin
      freq := Round(AudioFormat.SampleRate);
      format := AUDIO_S16SYS;
      channels := AudioFormat.Channels;
      callback := @MicrophoneCallback;
      userdata := pointer(Self);

      samples := 0;
      if Ini.InputDeviceConfig[CfgIndex].Latency > 0 then
        samples := 1 shl Round(Max(Log2(freq / 1000 * Ini.InputDeviceConfig[CfgIndex].Latency), 0));
    end;

    devName := nil;
    if UseName then
      devName := PChar(Name);

    // Keep S16 + channel count fixed so the callback matches AudioFormat.
    // Frequency may follow the device; SDL resamples. Do not allow format or
    // channel changes — format change would deliver S32 as if it were S16
    // (mic 1 appears on channels 1+2), and channel change/upmix fakes inputs.
    DevID := SDL_OpenAudioDevice(devName, 1, @spec, @spec,
        SDL_AUDIO_ALLOW_FREQUENCY_CHANGE);
    if DevID > 0 then
    begin
      if spec.freq <> Round(AudioFormat.SampleRate) then
        AudioFormat.SampleRate := spec.freq;
      Log.LogStatus('InputDevice "' + Name + '" capture ' +
          IntToStr(spec.channels) + 'ch ' + IntToStr(spec.freq) + 'Hz', 'SDL');
      if Ini.InputDeviceConfig[CfgIndex].Latency > 0 then
        Log.LogStatus('InputDevice "' + Name + '" opened with ' +
                      IntToStr(spec.samples) + ' samples (' +
                      IntToStr(round(spec.samples * 1000 / spec.freq)) +
                      'ms) buffer', 'SDL');
      SDL_PauseAudioDevice(DevID, 0);
    end
    else
      Log.LogError('InputDevice "' + Name + '" open failed: ' +
          string(SDL_GetError()), 'SDL');
  end;

  Result := (DevID > 0);
end;

function TSDLInputDevice.Stop(): boolean;
begin
  SDL_CloseAudioDevice(DevID);
  DevID := 0;
  Result := true;
end;

function TSDLInputDevice.GetVolume(): single;
begin
  Result := 0;
end;

procedure TSDLInputDevice.SetVolume(Volume: single);
begin
end;

function TAudioInput_SDL.GetName: String;
begin
  Result := 'SDL';
  if SDL_WasInit(SDL_INIT_AUDIO) <> 0 then
    Result := Result + ' (' + SDL_GetCurrentAudioDriver + ')';
end;

function TAudioInput_SDL.EnumDevices(): boolean;
var
  i:            integer;
  deviceIndex:  integer;
  maxDevices:   integer;
  name:         PChar;
  device:       TSDLInputDevice;
  spec:         TSDL_AudioSpec;
  dev:          TSDL_AudioDeviceID;
  channels:     integer;
  freq:         integer;
  allowed:      integer;
begin
  Result := false;

  LogSDLAudioInfo(true);

  maxDevices := SDL_GetNumAudioDevices(1);
  if maxDevices < 1 then
    maxDevices := 1;

  // init array-size to max. input-devices count
  SetLength(AudioInputProcessor.DeviceList, maxDevices);

  deviceIndex := 0;
  for i := 0 to High(AudioInputProcessor.DeviceList) do
  begin
    name := SDL_GetAudioDeviceName(i, 1);
    if (name = nil) and (i > 0) then
      break;

    // Request the device's native channel count. With 0, SDL picks stereo and
    // the sound server downmixes multi-channel interfaces (one mic per channel)
    // to 2 channels (#594). SDL_AUDIO_CHANNELS still overrides this.
    // Also request the device's native sample rate, so neither SDL nor the OS
    // resamples the mic (on Windows, WASAPI's AUTOCONVERTPCM would otherwise
    // convert e.g. 48 kHz to 44.1 kHz). URecord handles any rate.
    // Needs SDL >= 2.0.16 at runtime; older SDL and backends without format
    // info (ALSA, DirectSound) keep the old behaviour.
    // SDL_AUDIO_CHANNELS overrides autodetection (and is applied by SDL itself
    // when desired channels is 0). Prefer an explicit integer here so we can
    // also lock the open against channel renegotiation below.
    channels := StrToIntDef(GetEnvironmentVariable('SDL_AUDIO_CHANNELS'), 0);
    freq := 44100;
    if SDLGetAudioDeviceSpec(i, true, spec) then
    begin
      if channels = 0 then
        channels := Min(spec.channels, 8); // SDL2 supports at most 8 channels
      if (spec.freq > 0) then
        freq := spec.freq;
    end;

    FillChar(spec, SizeOf(spec), 0);
    spec.freq := freq;
    spec.format := AUDIO_S16SYS;
    spec.channels := channels;
    spec.samples := 0;

    // Probe what the backend actually captures. Request the native channel
    // count, but allow renegotiation so we learn the truth. Locking channels
    // (no ALLOW_CHANNELS_CHANGE) makes SDL upmix (e.g. mono→quad): mic 1 then
    // appears on channels 1+2 and 3+4 stay silent — looking like "4 channels"
    // in the UI while only one physical input works.
    allowed := SDL_AUDIO_ALLOW_FREQUENCY_CHANGE or
               SDL_AUDIO_ALLOW_FORMAT_CHANGE or
               SDL_AUDIO_ALLOW_CHANNELS_CHANGE;

    dev := SDL_OpenAudioDevice(name, 1, @spec, @spec, allowed);
    if dev < 1 then
      continue;

    if (channels > 0) and (spec.channels < channels) then
      Log.LogWarn('InputDevice "' + string(name) + '" reports ' +
          IntToStr(channels) + 'ch but capture opened as ' +
          IntToStr(spec.channels) +
          'ch (SDL would upmix the rest; using real channel count)', 'SDL')
    else if (channels > 0) and (spec.channels > channels) then
      Log.LogWarn('InputDevice "' + string(name) + '" opened as ' +
          IntToStr(spec.channels) + 'ch (device reports ' +
          IntToStr(channels) + 'ch)', 'SDL');

    SDL_CloseAudioDevice(dev);

    device := TSDLInputDevice.Create();
    device.Name := DEFAULT_SOURCE_NAME;
    device.UseName := false;
    if name <> nil then
    begin
      device.Name := name;
      device.UseName := true;
    end;

    device.MicSource := -1;
    device.SourceRestore := -1;
    SetLength(device.Source, 1);
    device.Source[0].Name := DEFAULT_SOURCE_NAME;

    // create audio-format info and resize capture-buffer array
    device.AudioFormat := TAudioFormatInfo.Create(
        spec.channels,
        spec.freq,
        asfS16
    );
    SetLength(device.CaptureChannel, device.AudioFormat.Channels);

    Log.LogStatus('InputDevice "' + device.Name + '"@' +
        IntToStr(device.AudioFormat.Channels) + 'x' +
        FloatToStr(device.AudioFormat.SampleRate) + 'Hz', 'SDL');

    AudioInputProcessor.DeviceList[deviceIndex] := device;
    Inc(deviceIndex);
  end;

  // adjust size to actual input-device count
  SetLength(AudioInputProcessor.DeviceList, deviceIndex);
  Log.LogStatus('#Input-Devices: ' + IntToStr(deviceIndex), 'SDL');
  Result := (deviceIndex > 0);
end;

function TAudioInput_SDL.InitializeRecord(): boolean;
begin
  Result := false;

  if SDL_InitSubSystem(SDL_INIT_AUDIO) = -1 then
    Exit;

  Initialized := true;
  Result := EnumDevices();
end;

function TAudioInput_SDL.FinalizeRecord: boolean;
begin
  CaptureStop;
  if Initialized then
  begin
    SDL_QuitSubSystem(SDL_INIT_AUDIO);
    Initialized := false;
  end;
  Result := inherited FinalizeRecord();
end;

initialization
  MediaManager.add(TAudioInput_SDL.Create);

end.
