# Tells the terminal where prompts, commands and output begin (OSC 133).
_vp_precmd() {
    local s=$?
    # Powerlevel10k does it by itself if asked before its first prompt. This
    # would get in its way.
    if (( $+functions[p10k] )); then
        typeset -g POWERLEVEL9K_TERM_SHELL_INTEGRATION=true
        return s
    fi
    [[ -n $_vp_ran ]] && builtin printf '\e]133;D;%s\a' $s
    _vp_ran=
    [[ $PS1 == *'133;A'* ]] || PS1=$'%{\e]133;A\a%}'$PS1$'%{\e]133;B\a%}'
    return s
}
_vp_preexec() {
    (( $+functions[p10k] )) && return
    _vp_ran=1
    builtin printf '\e]133;C\a'
}
typeset -ga precmd_functions preexec_functions
precmd_functions+=(_vp_precmd)
preexec_functions+=(_vp_preexec)
