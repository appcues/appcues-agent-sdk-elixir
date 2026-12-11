# Credo's default checks, strict, plus the atom-safety check: strings from a caller, the API or
# a model must never become atoms.
%{
  configs: [
    %{
      name: "default",
      files: %{
        included: ["lib/"],
        excluded: []
      },
      strict: true,
      checks: %{
        enabled: [
          {Credo.Check.Warning.UnsafeToAtom, []}
        ],
        disabled: []
      }
    }
  ]
}
