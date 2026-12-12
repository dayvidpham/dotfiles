{ config
, pkgs
, lib ? pkgs.lib
, ...
}:
let
  cfg = config.CUSTOM.services.easyeffects;

  inherit (lib)
    mkIf
    mkOption
    mkEnableOption
    types
    ;

  # Parse an Equalizer APO file (e.g. AutoEQ output) into an EasyEffects
  # equalizer plugin. Only "ON PK" (peaking) filters are supported; any other
  # filter line fails evaluation so a bad import is never silent.
  parseApo = file:
    let
      lines = lib.filter (l: l != "") (lib.splitString "\n" (builtins.readFile file));
      num = "(-?[0-9]+(\\.[0-9]+)?)";
      toFloat = s: 1.0 * builtins.fromJSON s;

      preampMatch = lib.findFirst (m: m != null) null
        (map (builtins.match "Preamp: ${num} [dD][bB].*") lines);
      preamp = if preampMatch == null then 0.0 else toFloat (builtins.head preampMatch);

      filterLines = lib.filter (lib.hasPrefix "Filter") lines;
      parseFilter = line:
        let
          m = builtins.match "Filter [0-9]+: ON PK Fc ${num} Hz Gain ${num} dB Q ${num}.*" line;
        in
        if m == null then
          throw "easyeffects: unsupported Equalizer APO line in ${toString file}: '${line}'. Only 'ON PK' filters are supported."
        else {
          frequency = toFloat (builtins.elemAt m 0);
          gain = toFloat (builtins.elemAt m 2);
          q = toFloat (builtins.elemAt m 4);
        };
      filters = map parseFilter filterLines;

      bands = lib.listToAttrs (lib.imap0
        (i: f: lib.nameValuePair "band${toString i}" (f // {
          type = "Bell";
          mode = "RLC (BT)";
          slope = "x1";
          mute = false;
          solo = false;
        }))
        filters);
    in
    {
      bypass = false;
      "input-gain" = preamp;
      "output-gain" = 0.0;
      mode = "IIR";
      "num-bands" = builtins.length filters;
      "split-channels" = false;
      left = bands;
      right = bands;
    };
in
{
  options.CUSTOM.services.easyeffects = {
    enable = mkEnableOption "EasyEffects audio effects daemon with an Equalizer APO output preset";

    presetName = mkOption {
      type = types.str;
      default = "equalizer-apo";
      description = "Name of the generated output preset, loaded at startup.";
    };

    apoFile = mkOption {
      type = types.path;
      default = ./easyeffects-equalizer-apo.txt;
      description = "Equalizer APO parametric EQ file to convert into the preset.";
    };
  };

  config = mkIf cfg.enable {
    services.easyeffects = {
      enable = true;
      preset = cfg.presetName;
      extraPresets.${cfg.presetName}.output = {
        blocklist = [ ];
        plugins_order = [ "equalizer#0" ];
        "equalizer#0" = parseApo cfg.apoFile;
      };
    };
  };
}
