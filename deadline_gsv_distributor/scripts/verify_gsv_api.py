"""Run this in Nuke's Script Editor, in a real script with GSVs defined,
BEFORE trusting deadline_gsv_distributor on a real job.

This tool was written against Foundry's public GSV Python API docs with
no running Nuke 17 instance available to test against. This script prints
what the API actually returns in your environment so you can compare it
against the assumptions documented at the top of gsv_utils.py -- in
particular whether `gsv_knob.value()` returns the nested-dict shape this
tool expects, and whether `getGsvValue`/`setGsvValue`/`getListOptions`
behave as documented for your GSV variable sets (including any non-
Default/nested VariableGroup sets your scripts use).

Usage: paste into the Script Editor with a representative multishot
script open, run it, and read the printed output.
"""

import nuke


def main():
    root = nuke.root()
    knob = root.knob("gsv")
    if knob is None:
        print("No 'gsv' knob on root -- this script has no GSVs defined.")
        return

    print("gsv_knob.value() ->")
    value = knob.value()
    print(repr(value))
    print("type: {}".format(type(value)))

    if not isinstance(value, dict):
        print(
            "MISMATCH: gsv_utils.py assumes value() returns a dict of "
            "{variable_set: {variable: current_value}}. Update "
            "gsv_utils.get_variable_sets() to match what you see above."
        )
        return

    for set_name, variables in value.items():
        print("\nVariable set: {}".format(set_name))
        for variable_name, current_value in variables.items():
            path = "{}.{}".format(set_name, variable_name)
            print("  variable: {} (current={!r})".format(variable_name, current_value))

            try:
                get_value = knob.getGsvValue(path)
                print("    getGsvValue(path) -> {!r}".format(get_value))
                if str(get_value) != str(current_value):
                    print(
                        "    MISMATCH: getGsvValue disagrees with value()'s "
                        "current_value for this path."
                    )
            except Exception as exc:
                print("    getGsvValue(path) raised: {!r}".format(exc))

            try:
                options = knob.getListOptions(path)
                print("    getListOptions(path) -> {!r}".format(options))
            except Exception as exc:
                print(
                    "    getListOptions(path) raised: {!r} "
                    "(expected for free-text/non-List variables)".format(exc)
                )

    print(
        "\nIf any 'MISMATCH' lines printed above, or a variable set you "
        "rely on (e.g. a nested VariableGroup per shot) did not show up "
        "in gsv_knob.value(), do not use deadline_gsv_distributor until "
        "gsv_utils.py is adjusted to match."
    )


main()
