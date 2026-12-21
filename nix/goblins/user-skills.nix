# Your own skills for an agent goblin (mkClaudeGoblin and mkCodexGoblin
# `skills`), as injected /etc files. See "Your own skills" in docs/USAGE.org.
{ pkgs }:
let
  inherit (pkgs) lib;
  managed = (import ./skills.nix { inherit pkgs; } { }).managed;

  # A string that is just a store path, or a path beneath one: a source, or
  # a derivation's output when it depends on one. Any other string is text,
  # whatever its context, such as an instruction naming a command.
  isPathString =
    value:
    builtins.isString value
    && builtins.hasContext value
    && builtins.match "${builtins.storeDir}/[0-9a-z]{32}-[^/[:space:]]+(/[^[:space:]]*)?" value != null;
  sourceOnly =
    string:
    builtins.all (context: !(context ? outputs) && !(context ? allOutputs)) (
      builtins.attrValues (builtins.getContext string)
    );
  # A flake input is an attribute set whose outPath is a store path string.
  isInput =
    value:
    builtins.isAttrs value && !lib.isDerivation value && value ? outPath && isPathString value.outPath;
  # Readable while evaluating, without building anything.
  isSource =
    value:
    builtins.isPath value
    || isPathString value && sourceOnly value
    || isInput value && sourceOnly value.outPath;
  # A derivation output cannot be read while evaluating.
  isOutput =
    value:
    lib.isDerivation value
    || isPathString value && !sourceOnly value
    || isInput value && !isSource value;
  isText = value: builtins.isString value && !isPathString value;
  sourcePath = value: if builtins.isAttrs value then value.outPath else value;
  child = parent: name: if builtins.isPath parent then parent + "/${name}" else "${parent}/${name}";
  visible = name: !(lib.hasPrefix "." name);

  # /etc file names accept these characters only (nix/internal/validate.nix).
  validPart = part: part != "." && part != ".." && builtins.match "[A-Za-z0-9_.-]+" part != null;
  validName = name: builtins.match "[A-Za-z0-9][A-Za-z0-9._-]*" name != null;
  validRelative = path: builtins.isString path && builtins.all validPart (lib.splitString "/" path);
  # The name in SKILL.md's YAML frontmatter, or null.
  frontmatterName =
    text:
    let
      lines = map (lib.removeSuffix "\r") (lib.splitString "\n" text);
      header =
        rest:
        if rest == [ ] then
          null
        else if builtins.head rest == "---" then
          [ ]
        else
          let
            more = header (builtins.tail rest);
          in
          if more == null then null else [ (builtins.head rest) ] ++ more;
      fields =
        if lines != [ ] && builtins.head lines == "---" then header (builtins.tail lines) else null;
      line = lib.findFirst (line: lib.hasPrefix "name:" line) null (
        if fields == null then [ ] else fields
      );
      # Drop a trailing comment and quotes: name: "x" # comment.
      value = lib.trim (builtins.head (builtins.split "[[:space:]]#" (lib.removePrefix "name:" line)));
      quoted = builtins.match "\"(.*)\"|'(.*)'" value;
    in
    if line == null then
      null
    else if quoted != null then
      lib.findFirst (v: v != null) "" quoted
    else
      value;
in
who:
{
  # The /etc folder that holds the agent's skills, such as codex/skills.
  directory,
  # Whether the agent reads a skill's agents/ folder (agents/openai.yaml).
  agentsFolder,
}:
skills:
let
  fail = message: throw "${who}: skills: ${message}";
  partRule = "use ASCII letters, digits, '.', '_' and '-'";

  # A skill's files are tagged: { source = path; }, { text = string; } or
  # { drv = derivation; }.
  # Every file beneath a source folder, by relative path; dotfiles skipped.
  folderFiles =
    describe: folder:
    let
      walk =
        prefix: dir:
        lib.concatLists (
          lib.mapAttrsToList (
            name: type:
            let
              rel = prefix + name;
              path = child dir name;
            in
            if !visible name then
              [ ]
            else if !validPart name then
              fail "${describe}: ${rel} cannot be mounted; ${partRule} in file and folder names"
            else if type == "directory" then
              walk "${rel}/" path
            else if type == "regular" then
              [ (lib.nameValuePair rel { source = path; }) ]
            else
              fail "${describe}: ${rel} is a ${type}; only regular files and folders are mounted"
          ) (builtins.readDir dir)
        );
    in
    builtins.listToAttrs (walk "" folder);

  # A source file or folder: its folder's files, or a file as SKILL.md.
  sourceFiles =
    describe: source:
    let
      path = sourcePath source;
      type = builtins.readFileType path;
    in
    if type == "directory" then
      folderFiles describe path
    else if type == "regular" then
      { "SKILL.md".source = path; }
    else
      fail "${describe} is a ${type}, not a file or folder";

  # skill name -> definition, from one top-level value.
  definitions =
    value:
    if builtins.isList value then
      merge (map definitions value)
    else if isSource value then
      let
        source = sourcePath value;
      in
      lib.mapAttrs (
        name: type:
        if type == "directory" then
          child source name
        else
          fail "a folder of skills holds only skill folders, but ${name} is a ${type}"
      ) (lib.filterAttrs (name: _: visible name) (builtins.readDir source))
    else if isOutput value then
      fail "a folder of skills cannot be a derivation output; use a path or a flake input"
    else if builtins.isAttrs value then
      value
    else
      fail "expected a folder of skills, an attribute set of skills or a list of those";
  merge = builtins.foldl' (
    merged: next:
    let
      both = builtins.attrNames (builtins.intersectAttrs merged next);
    in
    if both != [ ] then fail "skill ${builtins.head both} is defined more than once" else merged // next
  ) { };

  # A skill's files: relative path -> tagged file.
  skillFiles =
    name: definition:
    let
      describe = "skill ${name}";
      single =
        value:
        if isSource value then
          sourceFiles describe value
        else if lib.isDerivation value then
          { "SKILL.md".drv = value; }
        else if isOutput value then
          fail "${describe}: a folder from a derivation output is not supported; use a path or a flake input, or the derivation of a single SKILL.md"
        else if isText value then
          { "SKILL.md".text = value; }
        else
          fail "${describe}: expected a path, a derivation, text or an attribute set";
      fullForm =
        let
          unknown = builtins.attrNames (
            removeAttrs definition [
              "source"
              "text"
              "files"
              "agents"
            ]
          );
          base =
            if definition ? source then
              if isSource definition.source || lib.isDerivation definition.source then
                single definition.source
              else
                fail "${describe}: source must be a path, a flake input or a file derivation"
            else if isText definition.text then
              { "SKILL.md".text = definition.text; }
            else
              fail "${describe}: text must be a string";
          extra = definition.files or { };
          extraChecked =
            if !builtins.isAttrs extra then
              fail "${describe}: files must map relative paths to paths, derivations or text"
            else
              lib.mapAttrs (
                path: value:
                if !validRelative path then
                  fail "${describe}: files.\"${path}\" is not a relative path that can be mounted; ${partRule} in each part"
                else if base ? ${path} then
                  fail "${describe}: files.\"${path}\" is already provided by source"
                else if isSource value then
                  if builtins.readFileType (sourcePath value) != "regular" then
                    fail "${describe}: files.\"${path}\" must be a file"
                  else
                    { source = sourcePath value; }
                else if lib.isDerivation value then
                  { drv = value; }
                else if isText value then
                  { text = value; }
                else
                  fail "${describe}: files.\"${path}\" must be a path, a file derivation or text"
              ) extra;
          # Checked now, before mkGoblin validates the file names they make.
          withFiles = builtins.foldl' (files: value: builtins.seq value files) (base // extraChecked) (
            builtins.attrValues extraChecked
          );
          agents = definition.agents or { };
          openai =
            if !builtins.isAttrs agents || builtins.attrNames (removeAttrs agents [ "openai" ]) != [ ] then
              fail "${describe}: agents accepts only openai"
            else if !(agents ? openai) then
              { }
            else if withFiles ? "agents/openai.yaml" then
              fail "${describe}: agents.openai is set, but source or files already provides agents/openai.yaml"
            else if !builtins.isAttrs agents.openai then
              fail "${describe}: agents.openai must be an attribute set"
            else
              {
                "agents/openai.yaml".drv =
                  (pkgs.formats.yaml { }).generate "goblins-skill-${name}-openai.yaml"
                    agents.openai;
              };
        in
        if unknown != [ ] then
          fail "${describe}: unknown attribute ${builtins.head unknown}; expected source, text, files or agents"
        else if definition ? source == definition ? text then
          fail "${describe}: give exactly one of source and text"
        else
          withFiles // openai;
      files =
        if builtins.isAttrs definition && !isInput definition && !lib.isDerivation definition then
          fullForm
        else
          single definition;
      skillMd = files."SKILL.md" or null;
      # Read without context: only the name is checked; the mounted text keeps
      # its dependencies.
      readable =
        if skillMd ? text then
          builtins.unsafeDiscardStringContext skillMd.text
        else if skillMd ? source then
          builtins.readFile skillMd.source
        else
          null;
      declared = if readable == null then null else frontmatterName readable;
    in
    if !validName name then
      fail "${builtins.toJSON name} is not a valid skill name; use letters, digits, '.', '_' and '-', starting with a letter or digit"
    else if builtins.elem name managed then
      fail "${name} is a Goblins skill and cannot be replaced"
    else if skillMd == null then
      fail "${describe} has no SKILL.md"
    else if readable != null && declared == null then
      fail "${describe}: SKILL.md has no name in its frontmatter"
    else if readable != null && declared != name then
      fail "${describe}: SKILL.md is named ${builtins.toJSON declared} in its frontmatter; the names must match"
    else
      files;

  # injectedFiles takes text or derivations. Source files are copied, which
  # keeps the executable bit, so scripts stay runnable.
  mounted =
    name: rel: file:
    if file ? source then
      pkgs.runCommandLocal (lib.strings.sanitizeDerivationName "goblins-skill-${name}-${baseNameOf rel}")
        { }
        "cp ${lib.escapeShellArg "${file.source}"} $out"
    else
      file.text or file.drv;
  forAgent = lib.filterAttrs (rel: _: agentsFolder || !(lib.hasPrefix "agents/" rel));
in
lib.concatMapAttrs (
  name: definition:
  lib.mapAttrs' (rel: file: lib.nameValuePair "${directory}/${name}/${rel}" (mounted name rel file)) (
    forAgent (skillFiles name definition)
  )
) (definitions skills)
