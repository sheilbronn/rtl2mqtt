#!/bin/bash
# shellcheck shell=bash

# rtl2mqtt reads events from a RTL433 SDR and forwards them to a MQTT broker as enhanced JSON messages

# Enhanced and revamped for many new features, verboseness and flexibility by "sheilbronn"
# (inspired by work from "IT-Berater" and M. Verleun)

# Shell settings:
set -o noglob     # file name globbing is neither wanted nor needed (for security reasons)
set -o noclobber  # also disabled for security reasons
shopt -s assoc_expand_once # might lessen injection risks in bash 5.2+, FIXME: to be verified on bash 5.2
shopt -s expand_aliases    # expand aliases in non-interactive shells, too
busybox awk '{}' 1</dev/null 2>/dev/null && alias awk="busybox awk" # busybox awk is more efficient than other awk's (use if available)
e1()  { echo 1 ; }

# When extending this script: keep in mind possible attacks from the RF environment, e.g. a denial of service :
# a) DoS: Many signals per second > should fail gracefully by not being able to process them all
# b) DoS: Many (fake) sensors introduced (protocols * possible IDs) > arrays will become huge || inboxes for HASS announcements overflows
#    Simple fix: After 9999 HASS announcements recall all HASS announcements (FIXME), reset all arrays (FIXME'd for all arrays)
# c) exploits for possible rtl_433 decoding errors, transmit out of band values: test all read values for boundary conditions and syntax (e.g. number)

# exit codes: 1,2=installation/configuration errors; 3=.. ; 127=install errors; ; 99=DoS attack from radio environment or rtl_433 bug

alias cX="local - && set +x" # stop any verbosity locally
[[ $1 == "-x" ]] && alias cX='local - && set +x && echo == ${1:+1=$1}${2:+ 2=$2} === 1>&2' # used when debugging
alias sX="set -x"
cStdErr() { cX ; printf '%s\n' "$*" >&2 ; }
XPREP() { data="$1" ; cStdErr "DATA: $data" ; set -x ; } # prepare the $data for debugging purposes, e.g. with the content of a JSON message, and output it to stderr
alias XEXIT='set +x ; [[ "$data" ]] && cStdErr "DATA: $data" ; trap - EXIT ; exit' # stop verbosity and exit with the code given as argument, but first output the content of $data for debugging purposes
# XPREP '{"one":1}' ; data="..." ; XEXIT
# XEXIT() { set +x ; [[ "$data" ]] && echo DATA="$data" 1>&2 ; exit $1 ; }

GREPC() { sed 's/^ *//' | grep -E --color=auto "$@" ; } # grep with color to stderr
alias ifVerbose="((bVerbose))"
sName=${0##*/} && sName=${sName%.sh}
sMID=$( basename "${sName// }" .sh )
sID=$sMID
rtl2mqtt_optfile="$([ -r "${XDG_CONFIG_HOME:=$HOME/.config}/$sName" ] && echo "$XDG_CONFIG_HOME/$sName" || echo "$HOME/.$sName" )" # ~/.config/rtl2mqtt or ~/.rtl2mqtt
cDate() { cX ; a=$1 ; shift ; printf "%($a)T" "$@"; } # avoid a separate process to get the date

commandArgs=$*
dLog="/var/log/$sMID" # /var/log/rtl2mqtt is default, but will be changed to /tmp if not useable
aSignalsOther=( XCPU XFSZ PROF WINCH PWR SYS ) # signals that will be logged, but ignored or treated
sManufacturer="RTL"
sHassPrefix="homeassistant"
sRtlPrefix="rtl"                        # base topic for RTL sensors
sDateFormat="%Y-%m-%d %H:%M:%S" # format needed for OpenHab 3 Date_Time MQTT items - for others OK, too? - as opposed to ISO8601
sDateFormat="%Y-%m-%dT%H:%M:%S" # FIXME: test with T for OpenHAB 4
sStartDate=$(cDate "$sDateFormat") # start date of the script
sHostname=$(hostname)
basetopic=""                  # default MQTT topic prefix
rtl433_command="rtl_433"
rtl433_command=$(command -v $rtl433_command) || { cStdErr "$sName: $rtl433_command not found..." ; exit 126 ; }
rtl433_version=$($rtl433_command -V 2>&1 | awk -- '$2 ~ /version/ { print $3 ; exit }' ) || exit 126
declare -a rtl433_opts=( -M protocol -M noise:900 -M level -C si )  # generic options in all settings, e.g. -M level
declare -a rtl433_freqs=()
declare -a rtl433_rates=()
# rtl433_opts+=( $([ -r "$HOME/.$sName" ] && tr -c -d '[:alnum:]_. -' < "$HOME/.$sName" ) ) # FIXME: protect from expansion!
sSensorMatch=".*" # any sensor name to be considered will have to match this regex (to be used during debugging)
sMeteoRoundTo=0.5 # temperatures will be rounded to this x and humidity to 4*x (but see option -w below)
sWuBaseUrl="https://weatherstation.wunderground.com/weatherstation/updateweatherstation.php" # This is stable for years
sJsonNumPattern='^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$' # regex pattern for a JSON number

# xx=( one "*.log" ) && xx=( "${printf "%($*)T"nlaxx[@]}" ten )  ; for x in "${xx[@]}"  ; do echo "$x" ; done  ; XEXIT

# color definitions derived from from https://askubuntu.com/questions/1042234/modifying-the-color-of-grep :
grey="mt=01;30"; red="mt=01;31"; green="mt=01;32"; yellow="mt=01;33"; iyellow="mt=01;93" ;
blue="mt=01;34" ; purple="mt=01;35" ; cyan="mt=01;36" ; white="mt=01;37"

declare -i nHopSecs
declare -i nStatsSec=900
declare    sSuggSampleRate=250k # default for rtl_433 is 250k
# declare    sSuggSampleRate=1024k # default for rtl_433 is 250k, FIXME: check 1000k seems to be necessary for 868 MHz....
# declare    sSuggSampleRate=1500k # default for rtl_433 is 250k, FIXME: check 1000k seems to be necessary for 868 MHz....
declare    sSuggSampleModel=auto # -Y auto|classic|minmax
declare -i nLogPeriodSeconds=$(( 20*60 )) # about every NN minutes (after an reception): log the current status
declare -i nLogPeriodMessages=1000
declare -i nLastStatusSeconds=90
declare -i nRestartIfNoSeconds=$(( 2*3600 )) # if no radio event has been received for more than nn seconds, then restart
declare -i nUnannouncePeriod=3600   # if no reception for nn seconds, unannounce the sensor from HASS # FIXME: currently not working
declare -i nMinSecondsOther=5 # only at least every nn seconds, reducing flicker such as from motion sensors....
declare -i nMinSecondsWeather=$(( 90+6*60  )) # only at least every 50+n*60 seconds for unchanged meteo data (e.g. temperature, humidity)
declare -i nTimeStamp=$(cDate %s)-$nLogPeriodMessages # initialize it with a large, sensible assumption....
declare -i nTimeStampPrev
declare -i nTimeMinDelta=300
declare -i nPidDelta
declare -i nHour=0
declare -i nMinute=0
declare -i nSecond=0
declare -i nMqttLines=0
declare -i nReceivedCount=0
declare -i nSuppressedCount=0
declare -i nAnnouncedCount=0
declare -i nLastUnannouncedCheck=$(cDate %s) # time stamp of last unannounced check
declare    bPlannedTermination=""
declare    sLastAnnounced
declare -i nMinOccurences=3 # only announce a sensor after been received at least nn times, to avoid announcing spurious receptions from the radio environment
declare -i nTemperature10=999
declare -i nHumidity=999
declare -i nPrevMax=1       # start with 1 for non-triviality
declare -i nReadings=0
declare -i nUploads=0 # number of uploads to Wunderground
declare -i nRC
declare -i nLoops=0
declare -l bAnnounceHass=1 # default is yes for now
declare -i bRetained=0 # 1=make the value publishing retained or not (-r flag passed to mosquitto_pub)
declare -i bLogTempHumidity=0 # 1=log the values
declare -i bEveryMessage=0 # 1=process every message, 0=process selectively
declare -i _n # helper integer var
declare -A aWuUrls
declare -Ai aWuLastUploadTime
# declare -A aWhUrls
declare -A aWuPos
declare -A aMatchIDs # sensor ID that has to match before upload considered
declare -A aDewpointsCalc
declare -a hMqtt
declare -a aExcludes

declare -A  aPrevReadings # approx. 11 arrays
declare -A  aSecondPrevReadings
declare -Ai aCounts
declare -Ai aBands
declare -Ai aAnnounced
declare -A  aAnnouncedTopics
declare -A  aHassComponents # collected sensor infos
declare -A  aEarlierTemperVals10
declare -Ai aEarlierTemperTime
declare -Ai aEarlierHumidVals
declare -Ai aEarlierHumidTime
declare -Ai aLastPub
declare -Ai aLastReceivedTime # time stamp of last reception
declare -Ai aPrevReceivedTime # time stamp of second last reception
declare -A  aPrevId # distinguish between different sensors with different IDs on the same channel
declare -Ai aSensorToAddIds # add a sensor to the list of sensors where ids are to be added to the MQTT topics
declare -Ai aSensorWithoutIdToo
declare -a  aSuppressAttrs # attributes that will be eliminated from JSON msg on suppression
aSuppressAttrs+=( mic )

cEmptyArrays() { # reset the 11 arrays from above
    aPrevReadings=()
    aSecondPrevReadings=()
    aCounts=()
    aBands=()
    aAnnounced=()
    nAnnouncedCount=0
    aEarlierTemperVals10=()
    aEarlierTemperTime=()
    aEarlierHumidVals=()
    aEarlierHumidTime=()
    aLastPub=()
    aLastReceivedTime=()
    aPrevReceivedTime=()
    aPrevId=()
    aWuLastUploadTime=()
    }

export LANG=C
PATH="/usr/local/bin:/usr/local/sbin:/usr/bin:/usr/sbin:/bin:/sbin" # non-inheritance increases security


cJoin() { # join all arguments with a space, but remove any double spaces and any newlines
    cX
    local _r _val
    for _val in "$@" ; do
        _r="${_r//  / }${_r:+ }${_val//
/ }"
    done
    echo "${_r//  / }"
  }
  # XPREP; cJoin "1 ; XEXIT

# cPid()  { set -x ; printf $BASHPID ; } # get a current PID, support debugging/counting/optimizing number of processes started in within the loop
cPidDelta() { cX ; _n=$(printf %s "$BASHPID" ) ; (( _n=_n - ${_beginPid:=$_n} )) ; dbg PIDDELTA "$1: $_n ($_beginPid) "  ":$data:" ; _beginPid=$(( _beginPid + 1 )) ; nPidDelta=$_n ; }
cPidDelta() { : ; }
cIfJSONNumber() { cX ; [[ $1 =~ $sJsonNumPattern ]] && echo "$1" ; } # FIXME: superfluous ?
# XPREP; cIfJSONNumber 99 && echo ok ; cIfJSONNumber 10.4 && echo ok ; echo "${BASH_REMATCH[0]}"" ; cIfJSONNumber 10.4x && echo nok ; echo ${BASH_REMATCH[0]} ; XEXIT
cMult10() { cX ; local v=${1/#-./-0.} ; v=${v/#./0.} ; [[ ${v/#./0.} =~ ^([-]?)(0|[1-9][0-9]*)\.([0-9])([0-9]*)$ ]] && { echo "${BASH_REMATCH[1]}${BASH_REMATCH[2]#0}${BASH_REMATCH[3]}" ; } || echo $(( "$1" * 10 )) || return 1 ; true ; }
# XPREP; cMult10 -1.16 ; cMult10 -0.800 ; cMult10 1.234 || echo nok ; cMult10 -3.234 ; cMult10 66 ; cMult10 .900 ; cMult10 -.3 ; echo $(( "$(cMult10 "$(cMult10 "$(cMult10 1012.55)" )" )" / 3386 )) ; XEXIT
# cMult100() { cX ; [[ $1 =~ ^([-]?)(0|[1-9][0-9]*)\.([0-9]{0,1})([0-9]{0,1})([0-9]*)$ ]] && { echo "${BASH_REMATCH[1]}${BASH_REMATCH[2]:-0}${BASH_REMATCH[3]:-0}${BASH_REMATCH[4]:-0}" ; } || echo $(( ${1/#./0.} * 100 )) || return 1 ; true ; }
# XPREP; cMult100 ${1:-1.2} ; cMult100 -1.16 ; cMult100 -0.800 ; cMult100 1.234 || echo nok ; cMult100 -3.234 ; cMult100 66 ; cMult100 .900 ; echo $(( "$(cMult100 "$(cMult100 "$(cMult100 1012.55)" )" )" / 3386 )) ; XEXIT

# cDiv10() { : cX ; [[ $1.0 =~ ^([+-]?)([0-9]*)([0-9])(\.[0-9]+)?$ ]] && { v="${BASH_REMATCH[1]}${BASH_REMATCH[2]:-0}.${BASH_REMATCH[3]}" ; echo "${v%.0}" ; } || echo 0 ; }
cDiv10() {
    cX
    local x=$1 sign int frac
    [[ $x =~ ^([+-]?)([0-9]+)(\.([0-9]+))?$ ]] || { echo "$1"; return; }

    sign=${BASH_REMATCH[1]}
    int=${BASH_REMATCH[2]}
    frac=${BASH_REMATCH[4]}
    if (( ${#int} > 1 )); then
        echo "${sign}${int:0:${#int}-1}.${int: -1}${frac}"
    else
        echo "${sign}0.${int}${frac}"
    fi
}
# XPREP; cDiv10 12.3 ; XEXIT
# XPREP; cDiv10 -1.234 ; cDiv10 12.34 ; cDiv10 -32.34 ; cDiv10 -66 ; cDiv10 66 ; cDiv10 .900 ; XEXIT
# cTestFalse() { echo aa ; false ; } ; x=$(cTestFalse) && echo 1$x || echo 2$x ; XEXIT

log() {
    cX
    if [[ $sDoLog == dir ]] ; then
        cRotateLogdirSometimes "$dLog"
        local logfile="$dLog/$(cDate %H)"
        echo "$(cDate "%d %T")" "$*" >> "$logfile"
        [[ $bVerbose && $* =~ ^\{ ]] && { printf "%s" "$*" ; echo "" ; } >> "$logfile.JSON"
        [[ $bMoreVerbose && -t 2 ]] && dbg LOG "$*"
    elif [[ $sDoLog == file ]] ; then
        echo "$(cDate)" "$@" >> "$dLog.log"
    fi
  }

urlencode() { # URL-encode a string $1
    cX
    local string=$1
    local result=""
    local length=${#string}
    for (( i = 0; i < length; i++)); do
        local char=${string:i:1}
        case "$char" in
            [a-zA-Z0-9.~_-])    result+=$char ;;
            *)                  result+="%$(printf '%02X' "'$char")" ;;
        esac
    done
    echo "$result"
  }
  # url="https://www.example.com/some path with spaces/" ; urlencode "$url" ; XEXIT


cLogVal() { # log each value to a single file, args: device,sensor,$3=value
    cX
    [[ $sDoLog != dir ]] && return
    _v=$(cDiv10 "$(cMult10 "$3")") # round to 1 decimal digit
    dSensor="$dLog/$1/$2"
    [[ -d $dSensor ]] || mkdir -p "$dSensor"
    fDat="$dSensor/$(cDate %s)"
    ! [[ -f $fDat ]] && touch $fDat && echo "$_v" >> $fDat
    # remove files older than 2 days when the seconds randomly end in some digit:
    [[ $fDat =~ [9-9]$ ]] && find $dLog -mindepth 3 -xdev -type f -mtime +2 -print0 | xargs -0 -r rm -v &&
        dbg INFO "Cleaned value log $dSensor."
    return 0
  }

cLogFile() { # log message to a file, args: filename, message
    cX
    [[ $sDoLog == dir || $sDoLog == "" || ! -w $dLog ]] && return
    logfile="$dLog/${1:-logfile}.log"
    echo "$(cDate)" "$2" >> "$logfile"
    [[ -t 2 && $bMoreVerbose ]] && dbg LOGFILE "$logfile: $2"
  }

cLogMore() { # log to syslog logging facility, too.
    cX
    [[ $sDoLog == "" ]] && return
    _level=info
    (( $# > 1 )) && _level=$1 && shift
    [[ -t 2 ]] && echo "$sName: $*" 1>&2
    logger -p "daemon.$_level" -t "$sID" -- "$*"
    log "$@"
  }

dbg() { # output args to stderr, if bVerbose is set
	cX
     ifVerbose && { [[ $2 ]] && cStdErr "$1:" "${@:2:$#}" || cStdErr "DEBUG: $1" ; }
	}
    # XPREP; dbg ONE TWO || echo ok to fail... ; XEXIT
    # XPREP; bVerbose=1 ; dbg MANY MORE OF IT ; dbg "ALL TOGETHER" ; XEXIT
dbg2() { cX ; ((bMoreVerbose)) && dbg "$@" ; }  # predefine it now to do nothing, but allow to redefine it later

cMapFreqToBand() {
    cX
    [[ $1 =~ ^43  ]] && echo 433 && return
    [[ $1 =~ ^86  ]] && echo 868 && return
    [[ $1 =~ ^91  ]] && echo 915 && return
    [[ $1 =~ ^149 || $1 =~ ^150 ]] && echo 150 && return
    # FIXME: extend for any further bands
    }
    # XPREP; cMapFreqToBand 868300000 ; XEXIT

cCheckExit() { # beautify $data and output it, then exit. Only for debugging purposes.
    command -v jq && jq . <<< "$data" # "${@:-$data}"  1>&2 || echo "$data" 1>&2
    exit 0
  }
    # XPREP '{"one":1}' ; cCheckExit # '{"two":1}'

cExpandStarredString() {
    _esc="quote_star_quote" ; _str=$1
    _str=${_str//\"\*\"/$_esc}  &&  _str=${_str//\"/\'}  &&  _str=${_str//\*/\"}  &&  _str=${_str//$_esc/\"*\"}  && echo "$_str"
  }
  # XPREP; cExpandStarredString "${1:+*temperature*,}${1:+ *xhumidity\*,} ${3:+**xbattery**,} ${4:+*rain*,}" ; XEXIT

cRotateLogdirSometimes() {           # check for logfile rotation only with probability of 1/60
    cX
    if (( nMinute + nSecond == 67 )) && cd "$1" ; then
        _files="$(find . -xdev -maxdepth 2 -type f -size +1000k "!" -name "*.old" -exec mv '{}' '{}'.old ";" -exec gzip -f '{}'.old ";" -print0 | xargs -0 ;
                find . -xdev -maxdepth 2 -type f -size -270c -mtime +13 -exec rm '{}' ";" -print0 | xargs -0 )"
        nSecond+=1
        [[ $_files ]] && cLogMore "Rotated files: $_files"
    fi
  }

cMqttStarred() {		# options: ( [expandableTopic ,] starred_message, moreMosquittoOptions )
    cX
    _topic="/bridge/state"
    if (( $# > 1)) ; then
        _topic=$1
        [[ ! $1 =~ / || $1 =~ ^/ ]] &&  _topic="$sRtlPrefix/bridge/${1#/}" # add the bridge prefix, if no slash contained or no slash at beginning
        shift # reduce the arguments to the MQTT message only
        [[ $1 == log ]] && cLogMore "MQTTLOG: $1 $2"
    fi
    _topic=${_topic/#\//$basetopic} # add the base topic, if not already there (= if _topic starts with a slash)
    _arguments=( ${sMID:+-i $sMID} ${sUserName:+-u "$sUserName"} ${sUserPass:+-P "$sUserPass"} -t "$_topic" -m "$(cExpandStarredString "$1")" "${@:2}" ) # ... append further arguments
    [[ ${#hMqtt[@]} == 0 ]] && mosquitto_pub "${_arguments[@]}"
    for host in "${hMqtt[@]}" ; do
        # dbg2 "MQTT" "Publishing: ${_arguments[@]}"
        mosquitto_pub ${host:+-h $host} "${_arguments[@]}"
        _rc=$?
        (( _rc == 0 && ! bEveryBroker )) && return 0 # stop after first successful publishing
    done
    return $_rc
  }
  # XPREP; sRtlPrefix="rtl" ; basetopic="rtl/433" ; cMqttStarred "state" "{*okki*:null}" ; cMqttStarred "log" "{*loggi*:null}" ; cMqttStarred "/devvi/sensi" "{*tempi*:null}" ; exit 99

cMqttLog() {		# send a log message to the MQTT broker
    cX
    cMqttStarred log "$@"
  }

cMqttState() {	# log the state of the rtl bridge
    _ssid=$(iwgetid -r) # iwgetid might have been aliased to ":" if not available
    _stats="*sensors*:$nReadings,*announceds*:$nAnnouncedCount,*lastannounced*:*$sLastAnnounced*,*mqttlines*:$nMqttLines,*receiveds*:$nReceivedCount,*suppressed*:$nSuppressedCount,*cacheddewpoints*:${#aDewpointsCalc[@]},${nUploads:+*wuuploads*:$nUploads,}*lastfreq*:$sBand,*host*:*$sHostname*,${_ssid:+*ssid*:*$_ssid*,}*startdate*:*$sStartDate*,*lastreception*:*$(date "+$sDateFormat" -d @$nTimeStamp)*,*currtime*:*$(cDate)*"
    log "$_stats"
    cMqttStarred state "{$_stats${1:+,$1}}"
  }

# Parameters for cHassAnnounce: (Home Assistant auto-discovery)
# $1: MQTT "base topic" for states of all the sensors(s), e.g. "rtl/433" or "ffmuc"
# $2: Generic sensor model, e.g. a certain temperature sensor model
# $3: MQTT "subtopic" for the specific sensor instance,  e.g. ${model}/${ident}. ("..../set" indicates writeability)
# $4: Sensor identifier, or an empty string when not applicable
# $5: sensor type as text, e.g. "Temperature"
# $6: key of the JSON attribute carrying the state
# $7: sensor "class" (e.g. none, temperature, humidity, battery),
#     used in the announcement topic, in the unique id, in the (channel) name, and FOR the icon and the sensor class
# OpenHab: https://www.openhab.org/addons/bindings/mqtt.homeassistant
# Home Assistant: https://www.home-assistant.io/docs/mqtt/discovery
# Examples:
# cHassAnnounce "$basetopic" "Rtl433 Bridge" "bridge/state"  "0" "SensorCount"   ".sensorcount"   "none"
# cHassAnnounce "$basetopic" "Rtl433 Bridge" "bridge/state"  "0" "MqttLineCount" ".mqttlinecount" "none"
# cHassAnnounce "$basetopic" "${model}" "${model}/${ident}" "$ident" "Battery" ".battery_ok" "battery"
# cHassAnnounce "$basetopic" "${model}" "${model}/${ident}" "$ident" "Temperature"  ".temperature_C" "temperature"
# cHassAnnounce "$basetopic" "${model}" "${model}/${ident}" "$ident" "Humidity"  ".humidity" "humidity"
# cHassAnnounce "ffmuc" "$ad_devname"  "$node/publi../localcl.." "" "Readable Name"  ".count"  "$icontype"

cHassAnnounce() {
    dbg HASS "\$1=$1 \$2=$2 \$3=$3  \$4=$4  \$5=$5  \$6=$6 \$7=$7"
	local -
    local _topicpart=${3%/set} # if $3 ends in /set it is settable, but remove /set from state topic
 	local _devid=${_topicpart##*/}
	local _command_topic_str="$( [[ $3 != "$_topicpart" ]] && printf ",*cmd_t*:*~/set*" )"  # determined by suffix ".../set"

    local _dev_class=${7#none} # don't want "none" as string for dev_class
	local _state_class=\: # see https://developers.home-assistant.io/docs/core/entity/sensor/#available-state-classes
    local _component=sensor # default component
    local _jsonpath="$6"
    local _jsonpath_red="${_jsonpath//[^a-zA-Z0-9]/}" # "${_jsonpath//[ \/_-]/}" # cleaned and reduced, needed in unique id's
    # if $2 doesnt start with $_devid, then append it to $2 for better readability, but only if $2 is not empty and not already containing $_devid
    if [[ $2 && $2 == $_devid* ]] ; then
        _devname="$2"
        dbg HASSPATH1 "\$2=$2   \$devid=$_devid  \$_devname=$_devname"
    else
        _devname="${2:+$2 }($_devid)"
        dbg HASSPATH2 "\$2=$2   \$devid=$_devid  \$_devname=$_devname"
    fi
    local _icon=""  # mdi icons: https://pictogrammers.github.io/@mdi/font/7.3.67

    [[ $5 == START ]] && aHassComponents=() && return 0 # reset them
    if [[ $5 == LAST  ]] ; then
        dbg HASS "Components to be announced: ${aHassComponents[*]}"
        aHassComponents=()
        return 0 # reset them here, too
    fi

    #if [[ $_dev_class ]] ; then
    #    local _channelname="$_devname ${_dev_class^}" # derived from $7, if given
    #else
    #    local _channelname="$_devname ${4:+($4) }$5" # derived from $4 and $5
    #fi
    local _channelname="$_devname ${5:-${_dev_class^}}"
    
    local _sensortopic="${1:+$1/}$_topicpart"
	# local *friendly_name*:*${2:+$2 }$5*,
    local _unit="" # the presence of some "unit_of_measurement" makes it a Number in OpenHab

    # From https://www.home-assistant.io/docs/configuration/templating :
    # if $6 is not empty and only a word then prepend "value_json." to it
    local _value_template_str=""
    [[ $_jsonpath =~ ^\.[a-zA-Z_][a-zA-Z0-9_]*$ ]] && _jsonpath="value_json$6"
    if [[ $_jsonpath ]] ; then
        if [[ $_jsonpath =~ ^value_json. ]] ; then
            _value_template_str=",*value_template*:*{{ $_jsonpath }}*" #   generated something like: ... "value_template":"{{ value_json.battery_ok }}" ...
        else
            _value_template_str=",*value_template*:*$_jsonpath*" # generated something like: ... "value_template":"{ ... }"
        fi
    fi
    # other syntax for non-JSON is: local _value_template_str="${6:+,*value_template*:*{{ value|float|round(1) \}\}*}"

    # Openhab discovery only allow for these device_class'es:
    # battery, battery_charging, carbon_monoxide, cold, connectivity, door, garage_door, gas, heat, light, lock, moisture, motion,
    # moving, occupancy, opening, plug, power, presence, problem, running, safety, smoke, sound, tamper, update, vibration, window

    local _dev_class="$7"  _payload_on _payload_off _off_delay
    case "$_dev_class" in
        temperature*) _icon="thermometer"   ; _unit="°C"        ; _dev_class="temperature" ;; # _unit="\u00b0C"
        dewpoint)   _icon="thermometer"     ; _unit="\u00b0C"   ; _dev_class="temperature" ;;
        setpoint*)	_icon="thermometer"     ; _unit="%"	        ;;
        humidity)	_icon="water-percent"   ; _unit="%"	        ;;
        rain_*m)	_icon="weather-rainy"   ; _unit=${_dev_class#rain_} ; _state_class="total_increasing" ; _dev_class="precipitation" ;;
        wind_*_km_h) _icon="weather-windy"  ; _unit="km/h"	    ; _dev_class="wind_speed" ;;
        wind_*_m_s) _icon="weather-windy"   ; _unit="m/s"	    ; _dev_class="wind_speed" ;;
        wind_dir_deg) _icon="compass-rose"  ; _unit="°"         ; _dev_class="wind_direction" ;; # CHECK: other *_deg too?
        uvi)        _icon="weather-sunny"   ; _unit="#"         ;;
        pressure_*Pa) _icon="gauge" ; _unit=${_dev_class#pressure_} ; _dev_class="pressure" 	;;
        ppm)	    _icon="smoke"           ; _unit="ppm"	    ;;
        density*)	_icon="smoke"           ; _unit="ug_m3"	    ;;
        counter)	_icon="counter"         ; _state_class="total_increasing" ; _dev_class="" ;;
		clock)	    _icon="clock-outline"   ; _dev_class="timestamp" ;;
		signal_strength) _icon="signal"     ; _unit="dB"	    ;;
        switch)     _icon="toggle-switch"   ; _component=binary_sensor ; _dev_class=switch ;;
        motion)     _icon="motion-sensor"   ; _component=binary_sensor ;;
        button01)   _icon="gesture-tap"     ; _component=binary_sensor ; _dev_class="" ; _payload_on=1 ; _off_delay=2 ;;
        button)     _icon="gesture-tap-button" ; _component=binary_sensor ;;
        buttonCode) _icon="remote" ; _state_class=""  ; _dev_class="" 	;;
        buttonStr)  _icon="remote" ; _component=binary_sensor ; _state_class=""  ; _dev_class="" ; _payload_on=1 ; _off_delay=2 ;;
        dipswitch)  _icon="dip-switch" ;;
        code)       _icon="lock" ;;
      # newbattery) _icon=""   ; _unit="#"    ; _state_class=""  ;;
      # battery*)   _unit="B*" ;;  # 1 for "OK" and 0 for "LOW".
        zone)       _icon="vector-intersection" ; _unit="#" ; _dev_class="" ;;
        control)    _icon="cog-outline"     ; _dev_class="" ;; # e.g. "Markisol 433Mhz (Markisol, E-Motion, BOFU, Rollerhouse, BF-30x, BF-415 curtain remote) (191)
        unit)       _icon="group"           ; _unit="#"     ;;
        learn)      _icon="plus"            ; _unit="#"     ; _state_class="total_increasing" ;;
        channel)    _icon="format-list-numbered" ; _unit="#" ; _dev_class="" ;; # or _unit=""
        voltage)    _icon="flash"           ; _unit="V"     ;;
        power)      _icon="power-socket"    ; _unit="W"     ;;
        energy)     _icon="counter"         ; _unit="kWh"   ; _state_class="total" ;;
        battery|batteryVal)	_icon=""        ; _unit="#"	    ; _dev_class=battery ;;
        newbattery) _icon="battery-check"   ; _component=binary_sensor ; _dev_class="" ; _payload_on=1 ;;
        battery_ok) _icon="" ; _component=binary_sensor ; _dev_class=battery ; _payload_on=0 ; _channelname="Battery Low" ;; # name change!
        sendmode)   _icon="toggle-switch" ; _component=binary_sensor ; _dev_class="" ; _payload_on=1 ;;
        cmd)        _icon="hammer"          ; _component=sensor ; _unit="#"; _state_class="" ; _dev_class=""  ;; # e.g. cmd=62
        # cmd)        _icon="command"       ; _state_class="" ;; # e.g. cmd=62
        raw)        _icon="sensor"          ; _dev_class=""  ;;
        *_pct)      _icon="percent"        ; _unit="%"     ; _dev_class="" ;;
        data)       _icon=""        ; _dev_class=""  ;;
		none)		_icon="" ; _dev_class="" ;;
        *)          cLogMore "Notice: special icon and/or unit not defined for '$7'"
    esac
    _channelname=${_channelname#"$_devname "} # for testing better naming of channels
    [[ $_payload_on ]] && _payload_off=$(( 1 - _payload_on )) # if payload_on is 1, then payload_off is 0, and vice versa
    _icon=${_icon:+,*icon*:*mdi:$_icon*}
    if [[ $_state_class == : ]] ; then
         [[ $_unit && $_unit != "#" ]] && _state_class="measurement" || _state_class=""
    fi
    if [[ $_unit ]] ; then
        [[ $_unit != null ]] && _unit="*${_unit}*"
        _unit=",*unit_of_measurement*:$_unit"
    fi

    _dev_class_l=${_dev_class:+,*device_class*:*$_dev_class*}
    # dbg DEV_CLASS _dev_class=$_dev_class_l

    #EXAMPLE: "humidity": { "platform": "sensor", "device_class": "humidity", "unit_of_measurement": "%", "value_template": "{{ value_json.humidity }}",
    # "unique_id": "weather_station_01_humidity","name": "Humidity"     },
    local _cmp="*_dev_class*: { *platform*: *sensor*${_dev_class_l}${_unit}${_value_template_str},*unique_id*:*${sID},*name*:*$_channelname*}"
    aHassComponents+=("$_cmp")

    local _configtopicpart=${3,,}
          _configtopicpart=${_configtopicpart//[^a-z0-9]/} # remove everything except letters and digits
    local _topic="${sHassPrefix}/$_component/${1///}${_configtopicpart}$_jsonpath_red$_payload_off$_payload_on/config"  # e.g. homeassistant/sensor/rtl433bresser3ch109/{temperature,humidity}/config
          _configtopicpart="${_configtopicpart^}" # ... also capitalize first letter for readability
    local _device="*device*:{*name*:*$_devname*,*manufacturer*:*$sManufacturer*,*model*:*$2 ${protocol:+(${aProtocols[$protocol]}) ($protocol) }with id $_devid*,*identifiers*:[*${sID}${_configtopicpart}*],*sw_version*:*rtl_433 $rtl433_version*}"
    local _msg="*name*:*$_channelname*,*state_topic*:*$_sensortopic*,$_device$_dev_class_l"
          _msg="$_msg${_payload_on:+,*payload_on*:*$_payload_on*}${_payload_off:+,*payload_off*:*$_payload_off*}"
          _msg="$_msg${_off_delay:+,*off_delay*:$_off_delay},*unique_id*:*${sID}${_configtopicpart}${_jsonpath_red^[a-z]*}*"
          _msg="$_msg${_unit}${_value_template_str}${_command_topic_str}$_icon${_state_class:+,*state_class*:*$_state_class*}"
          # _msg="$_msg,*availability*:[{*topic*:*$basetopic/bridge/state*}]" # STILL TO DEBUG
          # _msg="$_msg,*json_attributes_topic*:*$_sensortopic*" # STILL TO DEBUG
    aAnnouncedTopics[${model_ident:-OTHER}]="$_topic" # remember that we announced this topic

    ifVerbose && (
        # export GREP_COLORS="mt=01;33:ms=01;33:mc=01;33:sl=:cx=:fn=35:ln=32:bn=32:se=36"
        export GREP_COLORS="$yellow"   # for the topic
        GREPC '^[^ ]*' <<< "$_topic" # |\{[^}]*}
        jq . <<< "{$(cExpandStarredString "$_msg")}" || echo "{$_msg}"
    )
    cMqttStarred "$_topic" "{$_msg}" -r
    return $?
  }

    # Other examples created by
    # homeassistant/sensor/Smoke-GS558-25612/Smoke-GS558-25612-noise/config :
    #  {"unit_of_measurement": "dB", "state_class": "measurement", "entity_category": "diagnostic", "name": "Smoke-GS558-25612-noise", "value_template": "{{ value|float|round(2) }}", "device":{"model": "Smoke-GS558", "identifiers": "Smoke-GS558-25612", "name": "Smoke-GS558-25612", "manufacturer": "rtl_433"}, "device_class": "signal_strength", "state_topic": "rtl_433/openhabian/devices/Smoke-GS558/25612/noise", "unique_id": "Smoke-GS558-25612-noise"}
    # homeassistant/sensor/Smoke-GS558-25612/Smoke-GS558-25612-snr/config :
    #  {"unit_of_measurement": "dB", "state_class": "measurement", "entity_category": "diagnostic", "name": "Smoke-GS558-25612-snr", "value_template": "{{ value|float|round(2) }}", "device":{"model": "Smoke-GS558", "identifiers": "Smoke-GS558-25612", "name": "Smoke-GS558-25612", "manufacturer": "rtl_433"}, "device_class": "signal_strength", "state_topic": "rtl_433/openhabian/devices/Smoke-GS558/25612/snr", "unique_id": "Smoke-GS558-25612-snr"}
    # homeassistant/sensor/Smoke-GS558-25612/Smoke-GS558-25612-rssi/config :
    #  {"unit_of_measurement": "dB", "state_class": "measurement", "entity_category": "diagnostic", "name": "Smoke-GS558-25612-rssi",
    #   "value_template": "{{ value|float|round(2) }}",
    #   "device":{"model": "Smoke-GS558", "identifiers": "Smoke-GS558-25612", "name": "Smoke-GS558-25612", "manufacturer": "rtl_433"},
    #   "device_class": "signal_strength", "state_topic": "rtl_433/openhabian/devices/Smoke-GS558/25612/rssi", "unique_id": "Smoke-GS558-25612-rssi"}
    # by esphome:
    # homeassistant/sensor/esp32-wroom-a/living_room_temperature/config
    #   {dev_cla:"temperature",unit_of_meas:"C",stat_cla:"measurement",name:"Living Room Temperature",
    #    stat_t:"esp32-wroom-a/sensor/living_room_temperature/state",avty_t:"esp32-wroom-a/status",uniq_id:"ESPsensorliving_room_temperature",
    #    dev:{ids:"c8f09ef1bc94",name:"esp32-wroom-a",sw:"esphome v2023.2.4 Mar 11 2023, 16:55:12",mdl:"esp32dev",mf:"espressif"}}
    # homeassistant/sensor/esp32-wroom-a/atc_battery-level/config
    #   {dev_cla:"battery",unit_of_meas:"%",stat_cla:"measurement",name:"ATC Battery-Level",entity_category:"diagnostic",
    #    stat_t:"esp32-wroom-a/sensor/atc_battery-level/state",avty_t:"esp32-wroom-a/status",uniq_id:"ESPsensoratc_battery-level",
    #    dev:{ids:"c8f09ef1bc94",name:"esp32-wroom-a",sw:"esphome v2023.2.4 Mar 11 2023, 16:55:12",mdl:"esp32dev",mf:"espressif"}}
    #
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-UTC/config {device_class:"timestamp",name:"Timestamp",entity_category:"diagnostic",enabled_by_default:false,icon:"mdi:clock-in",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/time",unique_id:"Bresser-3CH-1-180-UTC",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/device_automation/Bresser-3CH-1-180/Bresser-3CH-1-180-CH/config {automation_type:"trigger",type:"button_short_release",subtype:"button_1",topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/channel",platform:"mqtt",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-B/config  {device_class:"battery",name:"Battery",unit_of_measurement:"%",value_template:"{{ float(value) * 99 + 1 }}",state_class:"measurement",entity_category:"diagnostic",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/battery_ok",unique_id:"Bresser-3CH-1-180-B",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-T/config  {
        # device_class:"temperature",name:"Temperature",unit_of_measurement:"\u00b0C",value_template:"{{ value|float|round(1) }}",
        # state_class:"measurement",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/temperature_C",unique_id:"Bresser-3CH-1-180-T",
        # device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-H/config  {device_class:"humidity",name:"Humidity",unit_of_measurement:"%",value_template:"{{ value|float }}",state_class:"measurement",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/humidity",unique_id:"Bresser-3CH-1-180-H",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-rssi/config {device_class:"signal_strength",unit_of_measurement:"dB",value_template:"{{ value|float|round(2) }}",state_class:"measurement",entity_category:"diagnostic",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/rssi",unique_id:"Bresser-3CH-1-180-rssi",name:"rssi",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-snr/config  {device_class:"signal_strength",unit_of_measurement:"dB",value_template:"{{ value|float|round(2) }}",state_class:"measurement",entity_category:"diagnostic",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/snr",unique_id:"Bresser-3CH-1-180-snr",name:"snr",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}
    # homeassistant/sensor/Bresser-3CH-1-180/Bresser-3CH-1-180-noise/config {device_class:"signal_strength",unit_of_measurement:"dB",value_template:"{{ value|float|round(2) }}",state_class:"measurement",entity_category:"diagnostic",state_topic:"rtl_433/nextcloudpi/devices/Bresser-3CH/1/180/noise",unique_id:"Bresser-3CH-1-180-noise",name:"noise",device:{identifiers:["Bresser-3CH-1-180"],name:"Bresser-3CH-1-180",model:"Bresser-3CH",manufacturer:"rtl_433"}}

cHassRemoveAnnounce() { # removes ALL previous Home Assistant announcements
    declare -a _topics=( ".$sHassPrefix/sensor/+/config" ".$sHassPrefix/binary_sensor/+/config" ".$sHassPrefix/switch/+/config" )
    cLogMore "removing sensor announcements below each of ${_topics[*]/.} ..."
    declare -a _arguments=( ${sMID:+-i "$sMID"} -W 1 ${sUserName:+-u "$sUserName"} ${sUserPass:+-P "$sUserPass"} ${_topics[@]/./-t } --remove-retained --retained-only )
    [[ ${#hMqtt[@]} == 0 ]]  && mosquitto_sub "${_arguments[@]}"
    for host in "${hMqtt[@]}" ; do
        mosquitto_sub ${host:+-h $host} "${_arguments[@]}"
    done
    _rc=$?
    cMqttLog "{*event*:*debug*,*message*:*removed all announcements starting with $sHassPrefix returned $_rc.* }"
    return $?
 }

cAddJsonKeyVal() {  # cAddJsonKeyVal [ -b "beforekey" ] [ -n ] "key" "val" "jsondata" (use $data if $3 is empty, no quoting of JSON value numbers)
    cX
    local _bkey="" && [[ $1 == -b ]] && _bkey=$2 && shift 2
    local _nkey="" && [[ $1 == -n ]] && _nkey=1  && shift 1
    local _key=$1 _val=$2 _d=${3:-$data} PAIR
    local S='"' && [[ $_d =~ \{[[:space:]]*\* ]] && S='*' # apostrophe is either * or "

    if [[ ! $_nkey || $_val ]] ; then # don't append the pair if value empty and -n option given !
        [[ $_val =~ ^[+-]?(0|[1-9][0-9]*)(\.[0-9]+)?$ || $_val == null ]] || _val="$S$_val$S" # surround numeric _val by double quotes if not-a-number
        PAIR="$S$_key$S:$_val" # the pair to insert, e.g. "temperature":25 or "temperature":"25"
        
        if [[ $_d =~ (.*[{,][[:space:]]*"$S""$_key""$S"[[:space:]]*:[[:space:]]*)("$S"([^"$S"\\]|\\.)*"$S"|[+-]?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?|null|true|false)([[:space:]]*[,}].*)$ ]] ; then
            : replace val
            _d="${BASH_REMATCH[1]}$_val${BASH_REMATCH[7]}"
        elif [[ $_d =~ ^\{[[:space:]]*\}$ ]] ; then
            : insert into empty object
            _d="{$PAIR}"
        elif [[ $_bkey == BEGINNING ]] ; then
            : insert at beginning
            _d="{$PAIR,${_d#\{}"
        elif [[ $_bkey ]] && [[ $_d =~ (.*[{,])([[:space:]]*"$S""$_bkey""$S"[[:space:]]*:.*)$ ]] ; then    #  cHasJsonKey $_bkey
            : insert before key
            _d="${BASH_REMATCH[1]}$PAIR,${BASH_REMATCH[2]}" # FIXME: assuming the JSON wasn't empty
        else
            : insert at end
            _d="${_d/%\}/,$PAIR}"\}
        fi
    fi
    [[ $3 ]] && echo "$_d" || data="$_d"
 }
    # XPREP '{}' ; cAddJsonKeyVal "x" "2x" ; echo $data ; XEXIT # returns: '{"x":"2x"}'
    # XPREP '{"one":1}' ; cAddJsonKeyVal "x" "2x" ; echo $data ; cAddJsonKeyVal "n" "2.3" "$data" ; cAddJsonKeyVal "m" "-" "$data" ; XEXIT # returns: '{one:1,"x":"2"}'
    # XPREP '{"one":1}' ; cAddJsonKeyVal "one" "22" ; echo $data ; data='{"one":"1"}' ; cAddJsonKeyVal "one" "3333" "$data" ; XEXIT
    # XPREP '{"one":1}'; cAddJsonKeyVal "one" "aaa" ; XEXIT
    # XPREP; cAddJsonKeyVal "donot"  ""  '{"one":1}'  ; cAddJsonKeyVal -b one "donot"  ""  '{"zero":0,"one":1}'  ; XEXIT # returns: '{"one":1,"donot":""}'
    # XPREP; cAddJsonKeyVal "floati" "5.5" '{"one":1}' ; XEXIT # returns: '{"one":1,"floati":5.5}'
    # XPREP; cAddJsonKeyVal "one" "5.5" '{"one":1,"two":"xx"}' ; cAddJsonKeyVal "two" "nn" '{"one":1,"two":"xx"}' ; XEXIT # returns: '{"one":1,"floati":5.5}'
    # XPREP; cAddJsonKeyVal -n notempty "" '{"one":1,"two":"xx"}' ; cAddJsonKeyVal empty "" '{"one":1,"two":"xx"}' ; XEXIT # returns '{"one":1,"two":"xx"}'
    # XPREP; cAddJsonKeyVal -b one "one" null  '{"zero":0,"one":"(none)","two":2}'  ; XEXIT # returns: '{"zero":0,"one":null}'
    # XPREP; cAddJsonKeyVal -b BEGINNING "SOME" null  '{"zero":0,"one":"(none)","two":2}'  ; XEXIT # returns: {"SOME":null,"zero":0,"one":"(none)","two":2}
    # XPREP; cAddJsonKeyVal -b BEGINNING "SOME" null  '{*zero*:0}'  ; XEXIT # returns: {"SOME":null,"zero":0,"one":"(none)","two":2}
    # XPREP; cAddJsonKeyVal -b BEGINNING "two" "3"  '{"zero":0,"one":"(none)","two":2}'  ; XEXIT # returns: {"zero":0,"one":"(none)","two":3}

cHasJsonKey() { # cHasJsonKey([-v] key [jsonstring]): simplified check to check whether the JSON ${2:-$data} has key $1 (e.g. "temperat.*e")  (. is for [a-zA-Z0-9])
    cX
    local _key     && [[ $1 == -k ]] && _key=1     && shift 1  # -k: echo the key found, otherwise just return 0/1
    local _verbose && [[ $1 == -v ]] && _verbose=1 && shift 1  # -v: verbose output for debugging
    local S='"' && [[ ${2:-$data} =~ \{[[:space:]]*\* ]] && S='*' # apostrophe is either * or "
    [[ ${2:-$data} =~ [{,][[:space:]]*$S(${1//\./[a-zA-Z0-9]})$S[[:space:]]*: ]] || return 1 # return early if key not found
    local _k=${BASH_REMATCH[1]}
    [[ ! $_k =~ ^[a-zA-Z_][a-zA-Z0-9_-]*$ ]] && return 1 # also ensure a reduced character set for JSON keys
    [[ $1  =~ \*|\[   ]] && echo "$_k" && return 0  # output the first found key, only if multiple fits potentially possible
    [[ $_key     ]] && echo "$_k"
    [[ $_verbose ]] && e1
    return 0
 }
    # XPREP; j='{"dewpoint":"null","battery" :100}' ; cHasJsonKey "dewpoi.*" "$j" && echo yes ; cHasJsonKey batter[y] "$j" && echo yes ; cHasJsonKey batt*i "$j" || echo no ; XEXIT
    # XPREP '{"dipswitch" :"++---o--+","rbutton":"11R"}' ; cHasJsonKey dipswitch  && echo yes ; cHasJsonKey jessy "$data" || echo no ; XEXIT
    # XPREP '{"dipswitch" :"++---o--+","rbutton":"11R"}' ; cHasJsonKey -v dipswitch  && echo yes ; cHasJsonKey jessy "$data" || echo no ; XEXIT

cRemoveQuotesFromNumbers() { # removes double quotes from JSON numbers in $1 or $data
    cX
    local _d="${1:-$data}"
    while [[ $_d =~ ([,{][[:space:]]*)\"([^\"]*)\"[[:space:]]*:[[:space:]]*\"([+-]?(0|[1-9][0-9]*)(\.[0-9]+)?)\" ]] ; do
        # echo "${BASH_REMATCH[0]}  //   ${BASH_REMATCH[1]} //   ${BASH_REMATCH[2]} // ${BASH_REMATCH[3]}"
        _d="${_d/"${BASH_REMATCH[0]}"/"${BASH_REMATCH[1]}\"${BASH_REMATCH[2]}\":${BASH_REMATCH[3]}"}"
    done
    # _d="$( sed -e 's/: *"\([0-9.-]*\)" *\([,}]\)/:\1\2/g' <<< "${1:-$data}" )" # remove double-quotes around numbers
    [[ $1 ]] && echo "$_d" || data=$_d
 }
    # XPREP; x='"AA":"+1.1.1","BB":"-2","CC":"+3.55","DD":"-0.44"' ; data="{$x}" ; cRemoveQuotesFromNumbers ; : XEXIT ; echo $data ; cRemoveQuotesFromNumbers "{$x, \"EE\":\"-0.5\"}" ; XEXIT

cDeleteSimpleJsonKey() { # cDeleteSimpleJsonKey "key" "jsondata" (assume $data if jsondata empty)
    cX
    # shopt -s extglob
    local _d="${2:-$data}"
    local k
    local _f
    local S='"' && [[ $_d =~ \{[[:space:]]*\* ]] && S='*' # apostrophe is either * or "
    k=$(cHasJsonKey "$1" "$2")  && ! [[ $k ]] && k=$1
    # : debug3 "$k"
    if [[ $k ]] ; then  #       replacing:  jq -r ".$1 // empty" <<< "$_d" :
        if    [[ $_d =~ ([,{])([[:space:]]*$S$k$S[[:space:]]*:[[:space:]]*[0-9.eE+-]+[[:space:]]*)([,}])([[:space:]]*) ]] ||  # number: ^-?(0|[1-9][0-9]*)(\.[0-9]+)?([eE][-+]?[0-9]+)?$
              [[ $_d =~ ([,{])([[:space:]]*$S$k$S[[:space:]]*:[[:space:]]*$S[^$S]*$S[[:space:]]*)([,}])([[:space:]]*)  ]] ||  # string
              [[ $_d =~ ([,{])([[:space:]]*$S$k$S[[:space:]]*:[[:space:]]*\[[^\]]*\][[:space:]]*)([,}])([[:space:]]*)  ]] ||  # array
              [[ $_d =~ ([,{])([[:space:]]*$S$k$S[[:space:]]*:[[:space:]]*\{[^\}]*\}[[:space:]]*)([,}])([[:space:]]*)  ]] ; then # curly braces, FIXME: max one level for now
            if [[ ${BASH_REMATCH[3]} == "}" ]] ; then
                # key-value pair is alone or at end of string
                _f="${BASH_REMATCH[1]/\{}${BASH_REMATCH[2]}"
            else
                _f="${BASH_REMATCH[2]}${BASH_REMATCH[3]}${BASH_REMATCH[4]}"
            fi
            _f=${_f/]/\\]} # escape any closing "]" in the found match
            _d=${_d/$_f} # do the removal!
        fi
    fi
    # cHasJsonKey "$@" && echo "$_d"
    [[ $2 ]] && echo "$_d" || data=$_d
 }
    # XPREP; cDeleteSimpleJsonKey "freq" '{"protocol":73,"id":11,"channel": 1,"battery_ok": 1,"freq":433.903,"temperature": 8,"BAND":433,"NOTE2":"=2nd (#3,_bR=1,260s)"}' ; XEXIT
    # XPREP '{"one":"a", "beta":22.1 }' ; cDeleteSimpleJsonKey "one" ; echo "$data" ; XEXIT ; cDeleteSimpleJsonKey beta ; echo "$data" ; cDeleteSimpleJsonKey two '{"alpha":"a","two":"xx"}' ; XEXIT
    # XPREP; cDeleteSimpleJsonKey three '{ "three":"xxx" }' ; XEXIT
    # XPREP '{"one" : 1,"beta":22}' ; cDeleteSimpleJsonKey one "$data" ; cDeleteSimpleJsonKey two '{"two":-2,"beta":22}' ; cDeleteSimpleJsonKey three '{"three":3.3,"beta":2}' ; XEXIT
    # XPREP '{"id":2,"channel":2,"battery_ok":1,"temperature_C":-12.5,"freq":433.902,"rssi":-11.295}' ; cDeleteSimpleJsonKey temperature_C ; cDeleteSimpleJsonKey freq ; XEXIT
    # XPREP '{"event":"debug","message":{"center_frequency":433910000, "other":"zzzzz"}}' ; cDeleteSimpleJsonKey message ; cCheckExit
    # XPREP '{"event":"debug","message":{"center_frequency":433910000, "frequencies":[433910000, 868300000, 433910000, 868300000, 433910000, 915000000], "hop_times":[61]}}' ; cDeleteSimpleJsonKey hop_times ; cDeleteSimpleJsonKey frequencies ; cCheckExit

cDeleteJsonKeys() { # cDeleteJsonKeys "key1 key2" ... "jsondata" (jsondata or $data, if empty)
    cX
    # last argument is the JSON data or $data if only one argument given
    local _keys="$1"  # key(s) to be deleted
    local _r="$data"
    if (($#>1)) ; then
        _r="${*:$#}"
        _keys="${*:1:($#-1)}"
    fi
    # dbg "cDeleteJsonKeys $*"
    for k in $_keys ; do   #   "${@:1:($#-1)}" ; do
        # k="${k//[^a-zA-Z0-9_ ]}" # only allow alnum chars for attr names for sec reasons
        # _d+=",  .${k// /, .}"  # options with a space are considered multiple options
        for k2 in $k ; do
            _r=$(cDeleteSimpleJsonKey "$k2" "$_r")
        done
    done
    # _r="$(jq -c "del (${_d#,  })" <<< "${@:$#}")"   # expands to: "del(.xxx, .yyy, ...)"
    (($#>1)) && echo "$_r" || data=$_r
 }
    # XPREP; cDeleteJsonKeys 'time mic' '{"time" : "2022-10-18 16:57:47", "protocol" : 19, "model" : "Nexus-TH", "id" : 240, "channel" : 1, "battery_ok":1, "temperature_C" : 21.600, "humidity":20}' ; XEXIT
    # XPREP; cDeleteJsonKeys five "one" "two" ".four five six" "*_special*" '{"one":"1", "two":2  ,"three":3,"four":"4", "five":5, "_special":"*?+","_special2":"aa*?+bb"}' ;  XEXIT
    # XPREP; cDeleteJsonKeys "eins" '{"eins":"1","zwei":2}'  ;  XEXIT

cComplexExtractJsonVal() {
    local -
    [[ $1 == . ]] || cHasJsonKey "$1" && jq -r --arg key "$1" '.[$key] // empty' <<< "${2:-$data}"
 }
    # XPREP '{"action":"good","battery":100}' ; cComplexExtractJsonVal action && echo yes ; cComplexExtractJsonVal notthere || echo no ; XEXIT
    # XPREP '{"groupi":{"action":"good","battery":100},"battery":100}' ; cComplexExtractJsonVal groupi && echo yes ; cComplexExtractJsonVal notthere || echo no ; XEXIT
    # XPREP '{"groupi":{"action":"good","battery":100},"battery":100}' ; cComplexExtractJsonVal . && echo yes ; XEXIT

cExtractJsonVal() { # avoid spawning jq for performance reasons
    # $1 = -n => JSON value must be numeric
    # $2 = -p => JSON value must be numeric and non-negative
    cX
    local _bNum= _bPos= _v=
    [[ $1 == -n ]] && shift 1 && _bNum=y
    [[ $1 == -p ]] && shift 1 && _bNum=y && _bPos=y
    [[ ${2:-$data} ]] || return 1

    if [[ ${2:-$data} ]] && cHasJsonKey "$1" ; then
        if [[ ${2:-$data} =~ [,{][[:space:]]*(\"$1\")[[:space:]]*:[[:space:]]*\"([^\"]*)\"[[:space:]]*[,}] ]] ||  # string ...
           [[ ${2:-$data} =~ [,{][[:space:]]*(\"$1\")[[:space:]]*:[[:space:]]*([+-]?(0|[1-9][0-9]*)(\.[0-9]+)?)[[:space:]]*[,}] ]] ; then # ... or number
            _v=${BASH_REMATCH[2]}
            if [[ $_v =~ $sJsonNumPattern || ! $_bNum ]] && [[ ! $_v =~ ^- || ! $_bPos ]] ; then
                echo "$_v"
            fi
            # will implicitly also return false since last command is the regex match, which will fail if the value is not a number or not positive when required
        fi
    else false ; fi # return error, e.g. if key not found
  }
  # XPREP '{ "action":"good" , "battery":99.5}' ; cPidDelta 000 && cPidDelta 111 ; cExtractJsonVal action ; cPidDelta 222 ; cExtractJsonVal battery && echo YES ; cExtractJsonVal notthere || echo no ; XEXIT
  # XPREP '{ "a":"k", "n":-99.5}' ; cExtractJsonVal a ; cExtractJsonVal n && echo YES ; cExtractJsonVal a && echo YES ; cExtractJsonVal -n n && echo YES ; cExtractJsonVal -n a || echo NO ; XEXIT
  # XPREP '{ "a":"k", "n":"-0.22", "s":"33.0C" }' ; cExtractJsonVal -n n && echo YES ; cExtractJsonVal -n s ; echo $? ; XEXIT

cAssureJsonVal() {
    cHasJsonKey "$1" && jq -er "if (.$1 ${2:+and .$1 $2} ) then 1 else empty end" <<< "${3:-$data}"
  }
  # XPREP '{"action":"null","battery":100}' ; cAssureJsonVal battery ">999" ; cAssureJsonVal battery ">9" ; XEXIT

longest_common_prefix() { # variant of https://stackoverflow.com/a/6974992/18155847
  [[ $1 == -s ]] && shift 1 && set -- "${1// }" "${2// }" # remove all spaces before comparing
  local prefix="" n=0
  ((${#1}>${#2})) && set -- "${1:0:${#2}}" "$2"  ||  set -- "$1" "${2:0:${#1}}" ## Truncate the two strings to the minimum of their lengths
  orig1=$1 ; orig2=$2

  ## Binary search for the first differing character, accumulating the common prefix
  while (( ${#1} > 1 )) ; do
    ((n = (${#1}+1)/2 ))
    if [[ ${1:0:$n} == ${2:0:$n} ]]; then
      prefix=$prefix${1:0:$n}
      set -- "${1:$n}" "${2:$n}"
    else
      set -- "${1:0:$n}" "${2:0:$n}"
    fi
  done
  ## Add the one remaining character, if common
  if [[ $1 == $2 ]]; then prefix=$prefix$1; fi
  # echo "$prefix"
  cMqttLog "{*event*:*compare*,*prefix*:*$prefix*,*one*:*$orig1*,*two*:*$orig2*}"

  [[ -z $prefix ]] && echo 0 && return 255
  (( ${#prefix} == ${#orig1} )) && echo 999 && return 0
  echo "${#prefix}" && return "${#prefix}"
 }
    # XPREP; longest_common_prefix abc4567 abc123 && echo yes ; echo ===== ; longest_common_prefix def def && echo jaa ; XEXIT

cEqualJson() {   # cEqualJson "json1" "json2" "attributes to be ignored" '{"action":"null","battery":100}'
    cX
    local _s1=$1 _s2=$2
    if [[ $3 ]] ; then
        _s1=$(cDeleteJsonKeys "$3" "$_s1")
        _s2=$(cDeleteJsonKeys "$3" "$_s2")
    fi
    [[ $_s1 == $_s2 ]] # return code is comparison value
 }
    # XPREP; data1='{"act":"one","batt":100}' ; data2='{"act":"two","batt":100}' ; cEqualJson "$data1" "$data1" && echo AAA; cEqualJson "$data1" "$data2" || echo BBB; cEqualJson "$data1" "$data1" "act other" && echo CCC; XEXIT
    # XPREP; data1='{ "id":35, "channel":3, "battery_ok":1, "freq":433.918,"temperature":22,"humidity":60,"dewpoint":13.9,"BAND":433}' ; data2='{ "id":35, "channel":3, "battery_ok":1, "freq":433.918,"temperature":22,"humidity":60,"BAND":433}' ; cEqualJson "$data1" "$data2" && echo AAA; cEqualJson "$data1" "$data2" || echo BBB; cEqualJson "$data1" "$data2" "freq" && echo CCC; XEXIT
    # XPREP; data1='{ "temperature":22,"humidity":60,"BAND":433}' ; data2='{ "temperature":22,"humidity":60,"BAND":433}' ; cEqualJson "$data1" "$data2" && echo AAA; cEqualJson "$data1" "$data2" || echo BBB; cEqualJson "$data1" "$data2" "freq" && echo CCC; XEXIT

cDewpoint() { # calculate a dewpoint from temp/humid/pressure and cache the result; side effect: set vDewptc, vDewptf, vDewSimple
    local _temperature=$(cDiv10 $(cMult10 "$1") ) _rh=${2/.[0-9]*} _rc=0 && set +x

    if [[ ${aDewpointsCalc[$_temperature;$_rh]} ]] ; then # check for precalculated, cached values
        IFS=";" read -r vDewptc vDewptf _n _rest <<< "${aDewpointsCalc[$_temperature;$_rh]}"
        ifVerbose && aDewpointsCalc[$_temperature;$_rh]="$vDewptc;$vDewptf;$((_n+1)); $_rest"
        dbg2 DEWPOINT "CACHED: aDewpointsCalc[$_temperature;$_rh]=${aDewpointsCalc[$_temperature;$_rh]} (${#aDewpointsCalc[@]})"
    else
        : "calculate dewpoint values for ($_temperature,$_rh)" # ignoring any barometric pressure for now
        _ad=0 ; limh=${limh:-52} ; div=${div:-5} ; (( _rh < limh )) && ((_ad= 10 * (limh - _rh) / div  )) # reduce by 12 at 16% (50-16=34)
        vDewSimple=$( cDiv10 $(( $(cMult10 "$_temperature") - 200 + 10 * _rh / 5 - _ad )) )   #  temp - ((100-hum)/5), when humid>50 and 0°<temp<30°C
        _dewpointcalc="$( gawk -v temp="$_temperature" -v hum="$_rh" -v vDewSimple="$vDewSimple" '
            BEGIN {  a=17.27 ; b=237.7 ;
                # Aragonite / 2005 article by Mark G. Lawrence in the Bulletin of the American Meteorological Society
                # https://journals.ametsoc.org/view/journals/bams/86/2/bams-86-2-225.xml
                TAR = temp - ((100-hum) / 5)

                # Magnus approximation:
                alpha = ((a*temp) / (b+temp)) + log(hum/100)
                TM = (b*alpha) / (a-alpha)

                # August-Roche-Magnus approximation:
                TARM = 243.04 * (log(RH/100) + ((17.625 * T) / (243.04 + T))) / (17.625 - log(RH/100) - ((17.625 * T) / (243.04 + T)))

                #  Magnus-Tetens formula and a four-term approximation by Buck (1981).
                # alpha2 = ((a*temp) / (b+temp)) + atan(0.067 * hum + 0.0025) + ((a * temp) / (b + temp)) * atan(0.067 * hum + 0.0025) - atan(0.067 * hum + 0.0025)**3 + ((a * temp) / (b + temp))**3
                # TMT= (b*alpha2) / (a-alpha2)

                # Alduchov and Eskridge
                a = 17.625 ; b = 243.04
                alphaAE = log(hum/100) + (a*temp) / (b+temp)
                TAE = b*alpha3 / (a-alphaAE)

                # Arden-Buck approximation (simplified without pressure, not OK for <0° ?!)
                B = 17.67 ; C = 243.5
                V = log(hum/100) + (B*temp) / (C+temp)
                TAB = C*V / (B-V)

                # Antoine approximation:
                es = 6.112 * exp((17.67 * temp) / (temp + 243.5))
                ea = hum/100 * es
                gamma = log(ea/6.112)
                TA = (243.5 * gamma) / (17.67 - gamma)

                printf( "%.1f %.1f %.1f %.2f %.2f %.2f %.2f %.2f %.2f",  TA, (TA*1.8)+32, TA-vDewSimple, TMT, TA, TAB, TM, TAR, TAE)
                if (hum<0 || TA!=TA || TM!=TM || TMT!=TMT ) exit(1) # best practice to check for a NaN value
            }' ; )"
        _rc=$?
        read -r vDewptc vDewptf vDeltaSimple _rest <<< "$_dewpointcalc"
        : "vDewptc=$vDewptc, vDewptf=$vDewptf"
        [[ $vDewptc ]] && {
            aDewpointsCalc[$_temperature;$_rh]="$vDewptc;$vDewptf;1;$vDewSimple;delta=$vDeltaSimple;${bVerbose:+,$_dewpointcalc}" # cache the calculations (and maybe the rest for debugging)
        }
        dbg2 DEWPOINT "calculations: $_dewpointcalc, #aDewpointsCalc=${#aDewpointsCalc[@]}"
        if (( ${#aDewpointsCalc[@]} > 4999 )) ; then # maybe an out-of-memory DoS attack from the RF environment
            declare -p aDewpointsCalc | xargs -n1 | tail -n +3 > "/tmp/$sID.dewpoints.$USER.txt" # FIXME: for debugging
            aDewpointsCalc=() && log "DEWPOINT: RESTARTED dewpoint caching."
        fi
    fi
    echo "$vDewptc" "$vDewptf"
    (( _rc != 0 )) && return $_rc
    [[ $bRewrite && $vDewptc != 0 ]] && vDewptc=$(cRound "$vDewptc") #  reduce flicker in dewpoint as in temperature reading
    [[ $vDewptc && $vDewptf && $vDewptc != +nan && $vDewptf != +nan ]]  # determine any other return value of the function
    }
    # XPREP; bVerbose=1 ; cDewpoint 11.2 100 ; echo "rc is $? ($vDewSimple,$_dewpointcalc)" ; cDewpoint 18.4 50 ; echo "rc is $? ($vDewSimple,$_dewpointcalc)" ; cDewpoint 18.4 20 ; echo "rc is $? ($_dewpointcalc)" ; cDewpoint 11 -2 ; echo "rc is $? ($_dewpointcalc)"; XEXIT
    # XPREP; bVerbose=1 ; cDewpoint 25 30 ; echo "$vDewSimple , $_dewpointcalc)" ; cDewpoint 20 40 ; echo "$vDewSimple , $_dewpointcalc)" ; cDewpoint 14 45 ; echo "$vDewSimple , $_dewpointcalc)" ; XEXIT
    # XPREP; bVerbose=1 ; for h in $(seq 70 -5 20) ; do cDewpoint 30 $h ; echo "$vDewSimple , $_dewpointcalc ========" ; done ; XEXIT

cDewpointTable() {
    declare -An aDewpointsDeltas
    # 52 5 are best for -10..45°C and 10..70% humidity (emphasizing: 20-45° and 40-70%), when compared to the Antoine formula
    for limh in {51..54..1} ; do # {51..54..1}
        for div in  {3..6..1} ; do # {3..6..1}
            unset aDewpointsCalc && declare -A aDewpointsCalc
            for temp in {-10..45..4} {20..45..6} ; do # {-10..45..4} {20..45..6}
                for hum in {20..70..5} {40..70..10} ; do # {20..70..5} {40..70..10}
                    cDewpoint "$temp" "$hum" > /dev/null
                    nDeltaAbs=$(cMult10 $vDeltaSimple) ; nDeltaAbs=${nDeltaAbs#-}
                    ((sum += nDeltaAbs * nDeltaAbs))
                    # printf "%3s %3s %5s %5s %4s %5s\n" $temp $hum $vDewptc $vDewSimple $vDeltaSimple $sum
                done
            done
            echo "$limh $div $sum"
            aDewpointsDeltas[$limh,$div]=$sum
            sum=0
            # echo ====================================================================================
        done
    done
 }
 # XPREP; cDewpointTable ; XEXIT

cRound() {
    cX
    local _val="$(cMult10 "$1")"
    (( f = sMeteoRoundTo * ${2:-1} , _val = ($_val + (_val < 0 ? -(f/2) : f/2)) / f * f ))
    cDiv10 $_val
    }
    # XPREP; sMeteoRoundTo=5 ; cRound -1.6 ; XEXIT
    # XPREP; sMeteoRoundTo=5 ; cRound -30 ; cRound -7 ; cRound 7 ; cRound 14 ; echo "should have been 0.5 and 1.5" ; XEXIT

[ -r "$rtl2mqtt_optfile" ] && _moreopts="$(sed -e 's/#.*//'  < "$rtl2mqtt_optfile" | tr -c -d '[:space:][:alnum:]_., -' | uniq )" && dbg "Read _moreopts from $rtl2mqtt_optfile"

[[ " $*" =~ " -v"      ]] && bVerbose=1 && _moreopts=${_moreopts//-v} # -v on command line restarts gathering any -v options
[[ " $*" =~ \ -F\ +[0-9]+ ]] && _moreopts=${_moreopts//-F [0-9][0-9][0-9]}  && _moreopts=${_moreopts//-F [0-9][0-9]} # one or more -F on the command line invalidate any other -F options from the config file
[[ " $*" =~ \ -s\ +[[:alnum:]]+ ]] && _moreopts=$(printf '%s' "$_moreopts" | tr '\n' ' ' | sed -E 's/(^|[[:space:]])-s[[:space:]]+[[:alnum:]]+/\1/g') # remove any -s options inherited from the config file if one specified on the command line
# -R -- on command line removes any protocol excludes:
[[ " $*" =~ " -R --" ]] && { _moreopts=${_moreopts//-R -[0-9][0-9][0-9]} ; _moreopts=${_moreopts//-R -[0-9][0-9]} ; dbg OPTREMV "-R --" ;}
# -R ++ on command line removes any protocol includes:
[[ " $*" =~ " -R ++" ]] && { _moreopts=${_moreopts//-R +[0-9][0-9][0-9]} ; _moreopts=${_moreopts//-R +[0-9][0-9]} ; dbg OPTREMV "-R ++" ;}
cLogMore "Gathered options: $_moreopts $*"
[[ " $*" =~ " -?" ]] && _moreopts="" # any -? on the command line invalidates any other options from the config file"
bVerbose= # reset for now

while getopts "?qh:pPt:S:drLl:f:F:M:X:H:AR:Y:Oij:JI:N:B:w:c:as:W:T:E:29vx" opt $_moreopts "$@"
do
    case "$opt" in
    \?) # emit help message
        { echo "Usage: $sName -h brokerhost -t basetopic -p -r -r -d -l -a -e [-F freq] [-f file] -q -v -x [-w n.m] [-W station,key,device]"
        echo "Special signals:"
        grep "trap_[a-z12]*(.*:" "$0" | sed 's/.*# //' ; } 1>&2 # e.g. VTALRM: re-emit all dewpoint calcs and recorded sensor readings (e.g. for debugging purposes)
        exit 1
        ;;
    q)  # HELP: quiet mode, no output except for errors
        bQuiet=1 # quiet mode, no output except errors
        ;;
    h)  # HELP: MQTT broker host, e.g. test.mosquitto.org or localhost
        # Configure the MQTT broker host here or in $HOME/.config/mosquitto_sub
        # syntax: -h USERNAME:PASSWORD@brokerhost:port or -h brokerhost:port or -h brokerhost
        sUserName=${OPTARG%%@*} ; sUserPass=${sUserName#*:}
        [[ $sUserPass == $sUserName ]] && sUserPass=""
        sUserName="${sUserName%:*}"
        sBrokerHost=${OPTARG#*@} ; sBrokerPort=${sBrokerHost#*:} ; sBrokerHost=${sBrokerHost%:*}
        case "$sBrokerHost" in     #  http://www.steves-internet-guide.com/mqtt-hosting-brokers-and-servers/
		test|mosquitto) mqtthost="test.mosquitto.org" ;; # abbreviation
		eclipse)        mqtthost="mqtt.eclipseprojects.io"   ;; # abbreviation
        hivemq)         mqtthost="broker.hivemq.com"   ;;
		*)              mqtthost="${sBrokerHost//[^0-9a-z_.]/}" ;; # limit the string for sec purposes
		esac
   		hMqtt+=( "$([[ ! "${hMqtt[*]}" == *"$mqtthost"*  ]] && echo "$mqtthost")" ) # gather them, but no duplicates
        # echo "${hMqtt[*]}"
        ;;
    P)  # HELP: MQTT messages shall be retained by the broker
        bRetained=1
        ;;
    t)  # HELP: choose another base topic for MQTT
        basetopic=$OPTARG
        ;;
    S)  # HELP: pass signal autosave option to rtl_433
        rtl433_opts+=(-S "$OPTARG")
        ;;
    d)  # HELP: delete (remove) all retained MQTT auto-discovery announcements (before starting), needs a newer mosquitto_sub
        bRemoveAnnouncements=1
        ;;
    r)  # HELP: rewrite and simplify output
        ((bRewrite)) && bRewriteMore=1 && dbg "Rewriting output even more ..."
        bRewrite=1
        ;;
    L)  # HELP:
        bLogTempHumidity=1
        ;;
    l)  # HELP: set log file or log dir resp.
        dLog=$OPTARG
        ;;
    f)  # HELP: where to read input from (MQTT|file)
        if [[ $OPTARG == "-" || $OPTARG == /dev/stdin ]] ; then
            cStdErr "ERROR: reading input from stdin currently not supported"
            exit 1
        elif [[ $OPTARG == MQTT || $OPTARG =~ MQTT: ]] ; then # syntax: -f MQTT:brokerhost:topicprefixforlistening
            fReplayfile=MQTT:
            OPTARG=${OPTARG#MQTT:} && OPTARG=${OPTARG#MQTT}
            hMqttSource=${OPTARG//:*}
            if [[ $hMqttSource == "-" ]] ; then
                hMqttSource=localhost
            elif [[ ! $hMqttSource ]] ; then
                hMqttSource=test.mosquitto.org
            fi
            sMqttTopic=${OPTARG##"${hMqtt[0]}"}
            sMqttTopic=${sMqttTopic#*:}

            # nMinSecondsOther=1
            # nMinOccurences=2
        else
            fReplayfile=$(readlink -f "$OPTARG") # file to replay (e.g. for debugging), instead of rtl_433 output
            nMinSecondsOther=0
            nMinOccurences=1
        fi
        dbg INFO "fReplayfile: $fReplayfile"
        ;;
    w)  # HELP: round temperature to this value and relative humidity to 4-times this value (_hMult)
        sMeteoRoundTo=$OPTARG
        ;;
    F)  # HELP: include frequency for rtl_433 (each -F for approx. 61 seconds)
        if   (( OPTARG == 868 )) ; then
            rtl433_freqs+=(-f 868.3M  ) # last tried: -Y minmax, also -Y autolevel -Y squelch   ,  frequency 868... MhZ - -s 1024k
        elif (( OPTARG == 915 )) ; then
            rtl433_freqs+=(-f 915M    )
        elif (( OPTARG == 27  )) ; then
            rtl433_freqs+=(-f 27.161M )
        elif (( OPTARG == 150 )) ; then
            rtl433_freqs+=(-f 150.0M)
        elif (( OPTARG == 433 )) ; then
            rtl433_freqs+=(-f 433.91M) #  -s 256k -f 433.92M for frequency 433... MhZ
        elif [[ $OPTARG =~ ^[1-9] ]] ; then # if the option start with a number, assume it's a frequency
            rtl433_freqs+=(-f "$OPTARG")
        elif [[ $OPTARG =~ ^http$ ]] ; then
            dbg "INFO" "Interpreting -F http as a -F option to rtl_433"
            rtl433_opts+=(-F "$OPTARG")
        else                             # interpret it as a -F option to rtl_433 otherwise
            dbg "INFO" "Interpreting -F $OPTARG as a -F option to rtl_433, i.e. as a frequency to hop to (e.g. for a frequency hopper), instead of a base topic for MQTT (which is set with -t)"
            rtl433_opts+=(-F "$OPTARG")
        fi
        [[ $OPTARG =~ ^[0-9] ]] && basetopic="$sRtlPrefix/$OPTARG"
        nHopSecs=${nHopSecs:-61} # (60/2)+11 or 60+1 or 60+21 or 7, i.e. should be a proper coprime to 60sec
        nStatsSec=$((10*(nHopSecs-1)))
        ;;
    s)  # HELP: set suggested rtl_433 sample rate
        sSuggSampleRate=${OPTARG//[^[:alnum:]]/} # keep only alphanumeric chars
        rtl433_rates+=( -s "$sSuggSampleRate" )
        ;;
    M)  # HELP: pass option -M xxx to rtl_433
        rtl433_opts+=(-M "$OPTARG")
        ;;
    X)  # HELP: pass -X option to rtl_433: flex decoder
        rtl433_opts+=(-X "$OPTARG")
        ;;
    H)  # HELP: # number of seconds to stay on each frequency band
        nHopSecs=$OPTARG
        ;;
    A)  # HELP: pass option -A to rtl_433
        rtl433_opts+=(-A)
        ;;
    R)  # HELP: include/exclude a protocol from decoding
        [[ $OPTARG == "++" ]] && { dbg INFO "Ignored any protocol includes from config file" ; continue ; }
        [[ $OPTARG == "--" ]] && { dbg INFO "Ignored any protocol excludes from config file" ; continue ; }
        rtl433_opts+=(-R "$OPTARG")
        if [[ ${OPTARG:0:1} =~ [+-] && $OPTARG =~ ^[+-][0-9]+ ]] ; then
            aExcludes+=("$OPTARG")
        else
            [[ ${OPTARG:0:1} != "-" ]] && dbg WARNING "Are you sure you didn't want to exclude protocol $OPTARG?!"
        fi
        ;;
    Y)  # HELP: pass option -Y xxx to rtl_433
        rtl433_opts+=(-Y "$OPTARG")
        sSuggSampleModel=$OPTARG
        ;;
    O)  # HELP: 
        bPreferIdOverChannel=1
        ;;
    i)  # HELP: 
        bAddIdToTopicAlways=1
        ;;
    J)  # HELP: 
        bAddIdToTopicIfNecessary=1
        ;;
    j)  # HELP: add id to topic for certain model_idents, e.g. if two sensors share a channel
        # NB: if the name begins with a plus "+" then additionally send topic without the id (TOBEIMPLEMENTED)
        sensor="${OPTARG#+}" # remove leading plus sign, if any
        aSensorToAddIds["$sensor"]=1
        [[ $OPTARG == $sensor ]] && aSensorWithoutIdToo["$sensor"]=1 # remember that we also want to send the topic without id
        dbg "INFO" "Will always add id to MQTT topic for model_ident $OPTARG: aSensorToAddIds["$sensor"]=1"
        ;;
    I)  # HELP: suppress a JSON attribute xxx from the output
        aSuppressAttrs+=("$OPTARG")
        ;;
    N)  # HELP: file with name mappings for sensor names (model_ident)
        fNameMappings=$OPTARG
        [[ -r $fNameMappings ]] || { echo "ERROR: Can't read $fNameMappings" 1>&2 ; exit 1 ; }
        ;;
    B)  # HELP: # prefix for MQTT messages
        sRtlPrefix=$OPTARG
        ;;
    p)  # HELP: # emit Home Assistant (HASS) compatible MQTT announcements
        bAnnounceHass=1
        ;;
    c)  # HELP: emit HASS MQTT announcements only after at least $nMinOccurences occurences... (0 for none)
        nMinOccurences=$OPTARG
        (( nMinOccurences <= 0 )) && bAnnounceHass=0
        ;;
    E)  # HELP: seconds before repeating any same (=unchanged equal) reading
        nMinSecondsOther=$OPTARG
        ;;
    T)  # HELP: # ask rtl_433 to exit after given time (e.g. seconds, also 12:34 or 1h23m45s)
        rtl433_opts+=(-T "$OPTARG")
        ;;
    a)  # HELP: emit every received signal and make HASS announcements immediately
        bAlways=1
        nMinOccurences=1
        ;;
    W)  # HELP: 
        command -v curl > /dev/null || { echo "$sName: curl not installed, but needed for uploading data ..." 1>&2 ; exit 126 ; }
        IFS=',' read -r _company _id _key _sensor _indoor _sensorid <<< "$OPTARG"  # Syntax e.g.: -W <Station-ID>,<-Station-KEY>,Bresser-3CH_1m,{indoor|outdoor}
        ifVerbose && echo WUNDERGROUD "_company=$_company, _id=$_id, _key=$_key, _sensor=$_sensor, _indoor=$_indoor, _sensorid=$_sensorid" 1>&2
        [[ $_indoor ]] || { echo "$sName: -W $OPTARG doesn't have at least three comma-separated values..." 1>&2 ; exit 2 ; }
        _company="${_company,,}" # lowercase the value
        aMatchIDs[$_company.$_sensor.$_sensorid]="$_sensor.$_sensorid" # content doesn't matter, just any value

        if [[ $_company == wunderground ]] ; then
            ifVerbose && echo WUNDERGROUD "Will upload data for device $_sensor as station ID $_id to Weather Underground..." 1>&2
            aWuUrls[$_sensor]="$sWuBaseUrl?ID=$_id&PASSWORD=$_key&action=updateraw&dateutc=now"
            dbg "aWuUrls[$_sensor]=${aWuUrls[$_sensor]}"
            [[ $_indoor == indoor ]] && aWuPos[$_sensor]="indoor" # add this prefix to temperature key id
            _key=""
            ifVerbose && echo "Upload data for $_sensor as station $_id ..."
        elif [[ $_company == whatsapp ]] ; then
            ## https://api.callmebot.com/whatsapp.php?phone=4917....&text=This+is+a+test&apikey=1234567
            ## _id=Whatsapp phone number, _key=apikey, _sensor=rtl-sensor, _indoor=ignored
            # dbg "Will call WhatsApp bot on phone $_id for device $_sensor ..."
            # aWhUrls[$_sensor]="phone=$_id&apikey=$_key"
            # ifVerbose && echo "WhatsApp data for $_sensor for phone $_id ..."
            ifVerbose && echo "NO MORE SUPPORT FOR: WhatsApp data for $_sensor for phone $_id ..."
        else
            log "$sName: -W $OPTARG has invalid company name $_company (WU)..." ; exit 2
        fi
        ;;
    2)  # HELP: for debugging alternatives within code
        bTryAlternate=1 # ease coding experiments (not to be used in production)
        ;;
    9)  # HELP: send to every mentioned broker (not only the first one?)
        bEveryBroker=1
        ;;
    v)  # HELP: increase verbosity
        if ifVerbose ; then
            bMoreVerbose=1
            rtl433_opts=( "-M noise:60" "${rtl433_opts[@]}" -v )
            dbg2() { cX ; ((bMoreVerbose)) && dbg "$@" ; }
        else
            bVerbose=1
            ((nTimeMinDelta /= 2))
            # shopt -s lastpipe  # FIXME: test lastpipe thoroughly
        fi
        ;;
    x)  # HELP: turn on shell command tracing in script from here on
        sX
        ;;
    *)  echo "ERROR: Option -$opt not understood." 1>&2
        exit 1
    esac
done

shift $((OPTIND-1))  # Discard all the options previously processed by getopts, any remaining options will be passed to mosquitto_pub further down on
# if $rtl433_rates is empty the use sSuggSampleRate
[[ -z ${rtl433_rates[0]} && $sSuggSampleRate ]] && rtl433_rates=( -s "$sSuggSampleRate" )
rtl433_opts+=( ${nHopSecs:+-H $nHopSecs -v} ${nStatsSec:+-M stats:1:$nStatsSec} "${rtl433_freqs[@]}" "${rtl433_rates[@]}" )
dbg RTL433OPTS "${rtl433_opts[*]}"
sMeteoRoundTo=$( cMult10 "$sMeteoRoundTo" )
((bMoreVerbose)) && for KEY in "${!aMatchIDs[@]}"; do dbg2 WUPLOAD "aMatchIDs[$KEY] = ${aMatchIDs[$KEY]}" ; done

if [[ $dLog == "-" || $dLog == "" ]] ; then
    dLog=""
    sDoLog=""
elif [[ -f $dLog.log ]] ; then  # want one logfile only
    sDoLog="file"
else
    sDoLog="dir"
    dModel="$dLog/model.dir"
    if mkdir -p "$dModel" && [[ -w $dLog ]] ; then
        :
    else
        dLog="/tmp/${sName// }" && cLogMore "Defaulting to dLog $dLog"
        mkdir -p "$dModel" || { log "Can't mkdir $dModel" ; exit 1 ; }
    fi
    cd "$dLog" || { log "Can't cd to $dLog" ; exit 1 ; }
fi
# XPREP; cLogMore info "test test" ; XEXIT
# XPREP; log "test" ; XEXIT

# trap and ignore signals to avoid any interruption until the real traps are defined further down
trap '' INT TRAP URG USR1 USR2 VTALRM

# command -v jq > /dev/null || { _msg="$sName: jq might be necessary!" ; log "$_msg" ; echo "$_msg" 1>&2 ; }
command -v iwgetid > /dev/null || { _msg="$sName: iwgetid not found" ; log "$_msg" ; echo "$_msg" 1>&2 ; alias iwgetid : ; }

if [[ $fReplayfile ]]; then # for both file as well as MQTT...
    sBand="999"
    _band=${fReplayfile##*/} ; _band=${_band%%_*} # if a numeric sBand is the first part of the filename, e.g. 433 in 433_BresserCH1_...
    [[ $_band =~ ^[0-9]+$ ]] && sBand=$_band
    # build grep expression to exclude all protocols in aExcludes
    for p in "${aExcludes[@]}" ; do sProtExcludes+="|$p" ; done
    sProtExcludes=${sProtExcludes#|} # remove leading pipe char
    dbg2 EXCLUDES "${sProtExcludes//|/,}"
else
    _output=$( $rtl433_command "${rtl433_opts[@]}" -T 1 2>&1 )
    # echo "$_output" ; XEXIT
    sdr_tuner=$(awk '/^Found / { gsub(/^Found /, ""); gsub(/ tuner$/, ""); print; exit }' <<< "$_output")  # matches "Found Fitipower FC0013 tuner"
    sdr_freq=$(awk '/^.*Tuned to / { gsub(/.*Tuned to /, ""); gsub(/MHz\.$/, ""); print; exit }' <<< "$_output") # matches "Tuned to 433.900MHz."
    conf_files=$( awk -F \" -- '/^Trying conf/ { print $2 }' <<< "$_output" | xargs ls -1 2>/dev/null ) # try to find an existing config file
    sBand=$( cMapFreqToBand $(cExtractJsonVal sdr_freq) )
    [[ $sBand == "" ]] && sBand="UNKNOWN"
fi
basetopic="$sRtlPrefix/$sBand" # initial setting for basetopic

# Enumerate the supported protocols and their names, put them into array aProtocols, e.g. ....
# ...
# [215]  Altronics X7064 temperature and humidity device
# [216]* ANT and ANT+ devices
declare -A aProtocols
while read -r num name ; do
    [[ $num =~ ^\[([0-9]+)\]\*?$ ]] && aProtocols+=( [${BASH_REMATCH[1]}]="$name" )
done < <( $rtl433_command -R 99999 2>&1 )

cEchoIfNotDuplicate() {
    cX
    if [[ "$1..$2" != $gPrevData ]] ; then
        # ((bWasDuplicate)) && echo -e "\n" # echo a newline after some dots
        echo -e "$1${2:+\n$2}"
        gPrevData="$1..$2" # save the previous data
        # bWasDuplicate=""
    else
        printf "."
        # bWasDuplicate=1
    fi
 }

if ((bAnnounceHass && bMoreVerbose)) ; then
    cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/log ""  "Log Message"  ""  none
    cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/notannounced ""  "NotAnnounced"  ""  none
fi

_info="*host*:*$sHostname*,*version*:*$rtl433_version*,*tuner*:*$sdr_tuner*,*freq*:$sdr_freq,*additional_rtl433_opts*:*${rtl433_opts[*]}*,*logto*:*$dLog ($sDoLog)*,*rewrite*:*${bRewrite:-no}${bRewriteMore:-no}*,*nMinOccurences*:$nMinOccurences,*nMinSecondsWeather*:$nMinSecondsWeather,*nMinSecondsOther*:$nMinSecondsOther,*sMeteoRoundTo*:$sMeteoRoundTo"
if [[ -t 1 ]] ; then # probably running on a terminal
    log "$sName starting at $(cDate)"
    cMqttLog "{*event*:*starting*,$_info}"
else               # probably non-terminal
    declare _delay=3
    log "$sName starting in $_delay secs from $(cDate)"
    sleep $_delay
    _id=${INVOCATION_ID:+*$INVOCATION_ID*} # when used in systemd
    cMqttLog "{*event*:*starting*,$_info,*invocation_id*:${_id:-null},*message*:*delayed by $_delay secs*,*sw_version*=*$rtl433_version*,*user*:*$( id -nu )*,*cmdargs*:*$commandArgs*}"
fi

# Optionally remove any matching retained announcements
((bRemoveAnnouncements)) && cHassRemoveAnnounce && cMqttState "*note*:*removeAnnouncements*" &&
    mosquitto_sub ${sMID:+-i $sMID} ${sUserName:+-u "$sUserName"} ${sUserPass:+-P "$sUserPass"} -W 1 --retained-only --remove-retained -t "$sRtlPrefix/+"

trap_exit() {   # stuff to do when exiting
    local -i _rc=$? # must be first command in exit trap
    cX;
    cLogMore "$sName exit trap at $(cDate): removeAnnouncements=$bRemoveAnnouncements. Will also log state..."
    ((bRemoveAnnouncements)) && cHassRemoveAnnounce
    [[ $_pidrtl ]] && _pmsg=$( ps -f "$_pidrtl" | tail -1 )
    (( COPROC_PID )) && _cppid=$COPROC_PID && kill "$COPROC_PID" && { # avoid race condition for value of COPROC_PID after killing coproc
        wait "$_cppid" # Cleanup, may fail on purpose
        dbg "Killed coproc PID $_cppid and awaited rc=$?"
    }
    nReadings=${#aPrevReadings[@]}
    cMqttState "*note*:*trap exit*,*exit_code*:$_rc, *collected_sensors*:*${!aPrevReadings[*]}*"
    cMqttLog "{*event*:*$( [[ $fReplayfile ]] && echo info || echo warning )*, *host*:*$sHostname*, *exit_code*:$_rc, *message*:*Exiting${fReplayfile:+ after reading from $fReplayfile}...*}${_pidrtl:+ procinfo=$_pmsg}"
    # logger -p daemon.err -t "$sID" -- "Exiting trap_exit."
    # rm -f "$conf_file" # remove a created pseudo-conf file if any
 }
trap 'trap_exit' EXIT

if [[ $fReplayfile =~ ^MQTT: ]] ; then
    echo "MQTT: $fReplayfile" 1>&2
    coproc COPROC (
        mosquitto_sub -h "$hMqttSource" ${sUserName:+-u "$sUserName"} ${sUserPass:+-P "$sUserPass"} -t "$sMqttTopic/#"
    )
elif [[ $fReplayfile == /dev/stdin ]] ; then
    exit 0 # doesn't work correctly, filtered out above at command line parsing
elif [[ $fReplayfile ]] ; then
    coproc COPROC (
        sleep 2
        shopt -s extglob ; export IFS=' '

        # try to save some data from the file name, might be needed later
        IFS="_" read -r -a aTopic <<< "${fReplayfile##*/}" # .. split the filename, e.g. "433_IBIS-Beacon_5577"
        sFnBand=${aTopic[0]}
        sFnModel=${aTopic[1]}
        sFnChannelOrId=${aTopic[2]}
        _yearmonth=$(date +%Y-%m) # calculate once the current year and month for replay time parsing
        # XPREP; : fReplayfile=$fReplayfile
        while read -t 2 -r line ; _rc=$? ; [[ $_rc == 0 ]] ; do
            : "line $line" #  e.g.   103256 rtl/433/Ambientweather-F007TH/1 { "protocol":20,"id":44,"channel":1,"freq":433.903,"temperature":19,"humidity":62,"BAND":433,"HOUR":16,"NOTE":"changed"}
            : "FRONT ${line%%{+(?)}" 1>&2
            data=${line##*([!{])} # data starts with first curly bracket...
            read -r -a aFront <<< "${line%%{+(?)}" # remove anything before an opening curly brace from the line read from the replay file
            if ! cHasJsonKey time && [[ ${aFront[1]} =~ ^([01][0-9]|2[0-3]):[0-5][0-9]:[0-5][0-9]$ ]] ; then
                if [[ ${aFront[0]} =~ ^[0-9]{1,2}$ ]]; then
                    # assuming the month and year to be the current year:
                    _replayTime=$(date -d "$_yearmonth-${aFront[0]} ${aFront[1]}" "+$sDateFormat" 2>/dev/null) 
                elif [[ ${aFront[0]} =~ ^[0-9]{4}-[0-9]{2}-[0-9]{2}$ ]]; then
                    # if the line starts with a full date, just use it with the time
                    _replayTime=$(date -d "${aFront[0]} ${aFront[1]}" "+$sDateFormat" 2>/dev/null) 
                fi # add day and the time back into the json, if it was successfully parsed
                [[ $_replayTime ]] && cAddJsonKeyVal time "$_replayTime" && _replayTime=""
            fi
            if ! cHasJsonKey model && ! cHasJsonKey since ; then # ... then try to determine "model" either from an MQTT topic or from the file name, but not from JSON with key "since"
                : frontpart="${aFront[-1]}"
                IFS='/' read -r -a aTopic <<< "${aFront[-1]}" # MQTT topic might be preceded by timestamps that are to be removed
                [[ ${aTopic[0]} == rtl && ${#aTopic[@]} -gt 2 ]] && {
                    sBand=${aTopic[1]}  # extract freq band from topic if non given in message
                    sModel=${aTopic[2]} # extract model from topic if non given in message
                }
                [[ ! $sModel ]] && sModel="$sFnModel" # if not in topic, then try to get it from the file name
                [[ ! $sBand ]] && sBand="$sFnBand"
                cHasJsonKey sensor_id && sModel="$(cExtractJsonVal sensor_id)"
                cAddJsonKeyVal model "${sModel:-UNKNOWN}"
                cAddJsonKeyVal BAND "${sBand:-null}"
                # dbg DATAF "$data"
            else
                : ! cHasJsonKey BAND && : cAddJsonKeyVal BAND "${sBand:-null}"
                sModel="$(cExtractJsonVal model)"
            fi
            dbg REPLAY "$data"
            ! cHasJsonKey id && ! cHasJsonKey channel && [[ $sFnChannelOrId ]] && cAddJsonKeyVal id "$sFnChannelOrId"
            echo "$data" # ; echo "EMITTING: $data" 1>&2
            # sleep 1
        done < "$fReplayfile"
        dbg INFO "Replay file ended, last rc=$_rc."
        sleep 3 ; # echo "COPROC EXITING." 1>&2
    )
    # Reconnect the coprocess's stdin to a new input file
    dbg "Replaying from $fReplayfile (${COPROC_PID}): ${COPROC[0]},${COPROC[1]},${COPROC[2]}"
    # exec ${COPROC[1]}<&0
    exec 0<&- # close my stdin
    # exec {COPROC[0]} </path/to/new/input/file

    sleep 2
else
    if ifVerbose && [[ -t 1 ]] ; then
        cLogMore "rtl_433 ${rtl433_opts[*]}"
        (( nMinOccurences > 1 )) && cLogMore "Will do MQTT announcements only after at least $nMinOccurences occurences..."
    fi
    # Start the RTL433 listener as a bash coprocess ... # https://unix.stackexchange.com/questions/459367/using-shell-variables-for-command-options
    coproc COPROC ( trap '' SYS VTALRM TRAP "${aSignalsOther[@]}" ; $rtl433_command ${conf_file:+-c "$conf_file"} "${rtl433_opts[@]}" -F json,v=8 2>&1 ; rc=$? ; sleep 3 ; exit $rc )
    # -F "mqtt://$mqtthost:1883,events,devices"

    sleep 1 # wait for rtl_433 to start up...
    _pidrtl=$( pidof "$rtl433_command" ) # hack to find the process of the - hopefully single - rtl_433 command
    # _pgrp=$(ps -o pgrp= ${COPROC_PID})
    [[ $_pidrtl ]] && _ppid=$( ps -o ppid= "$_pidrtl" ) &&  _pgrp=$( ps -o pgrp= "$_pidrtl" )
    # renice -n 15 "${COPROC_PID}" > /dev/null
    # renice -n 17 -g "$_pgrp" # > /dev/null
    _msg="COPROC_PID=$COPROC_PID, pgrp=$_pgrp, ppid=$_ppid, pid=$_pidrtl"
    dbg2 PID "$_msg"
    if ! (( _ppid == COPROC_PID )) ; then
        cLogMore "start of $rtl433_command failed: $_msg"
        cMqttLog "{*event*:*startfailed*,*host*:*$sHostname*,*message*:*$rtl433_command ended fast: $_msg*}"
    else
        renice -n 15 "$_pidrtl" > /dev/null
        cMqttLog "{*event*:*debug*,*host*:*$sHostname*,*message*:*rtl_433 start: $_msg*}"

        if (( bAnnounceHass )) ; then
            ## cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "TestVal" .mcheck mcheck
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "START"          .IGNORE  START    &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "Announced Sensors Count" .announceds counter &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "Last Announced Sensor" .lastannounced none &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "Sensors Count"    .sensors    counter   &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "MqttLines Count"  .mqttlines  counter  &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "Readings Count"  .receiveds  counter  &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "Start date"     .startdate  clock    &&
            cHassAnnounce "$sRtlPrefix" "Rtl433 Bridge" bridge/state "" "LAST"           .IGNORE  LAST    &&
            nRC=$?
            (( nRC != 0 )) && echo "ERROR: HASS Announcements failed with rc=$nRC" 1>&2
            sleep 1
        fi
    fi
fi

# also install additional signal handlers

trap_int() {    # INT: log state and names of collected sensors to MQTT
    trap '' INT
    log "$sName signal INT: logging state to MQTT"
    cMqttLog "{*event*:*debug*,*message*:*Signal INT, will emit state message* }"
    cMqttState "*note*:*trap INT*,*collected_sensors*:*${!aPrevReadings[*]}* }" # FIXME: does it still work
    nLastStatusSeconds=$(cDate %s)
    [[ $fReplayfile && ! $fReplayfile =~ MQTT: ]] && exit 0 || trap 'trap_int' INT # FIXME: killing mosquitto_sub...
  }
trap 'trap_int' INT

trap_trap() {    # TRAP: toggle verbosity
    bVerbose=$( ifVerbose || e1 ) # toggle verbosity
    cMqttState
    _msg="Signal TRAP: toggled verbosity to ${bVerbose:-none}${fReplayfile:+, nHopSecs=$nHopSecs}, sBand=$sBand"
    log "$sName $_msg"
    cMqttLog "{*event*:*debug*,*host*:*$sHostname*,*message*:*$_msg*}"
  }
trap 'trap_trap' TRAP

trap_usr2() {    # USR2: remove ALL home assistant announcements (CAREFUL!) with .../sensor
    cHassRemoveAnnounce
    _msg="Signal USR2: resetting ALL home assistant announcements"
    log "$sName $_msg"
    cMqttLog "{*event*:*debug*,*message*:*$_msg*}"
  }
trap 'trap_usr2' USR2

trap_vtalrm() { # VTALRM: re-emit all dewpoint calcs and recorded sensor readings (e.g. for debugging purposes)
    for KEY in "${!aDewpointsCalc[@]}" ; do
        # _val=${aDewpointsCalc["$KEY"]}
        _msg="{*key*:*$KEY*,*values*:*${aDewpointsCalc["$KEY"]//\"/*}*}"
        dbg DEWPOINT "$KEY  $_msg"
        cMqttStarred dewpoint "$_msg"
    done

    # output all arrays, filter associative arrays starting with lowercase a
    _msg="$(declare -p | awk '$0~"^declare -A" && $3~"^a" { gsub("-A", "", $2); gsub("=.*", "", $3); printf("%s*%s(%s)*:%d" , sep, $3, $2, gsub("]=","") ) ; sep="," }' )"
    dbg ARRAYS "$_msg"
    cMqttStarred arrays "[$_msg]"

    declare -i nNowTime=$(cDate %s)

    for key in "${!aCounts[@]}"; do dbg KEY "${aCounts[$key]} $key" ; done
    # output ascending and sorted by count of readings, no security risk since keys had been cleaned from any suspicious characters
    for KEY in $(for key in "${!aCounts[@]}"; do echo "${aCounts[$key]} $key" ; done | sort -n | cut -d" " -f2-) ; do
        # alternative form for easier processing on server side (e.g. Home Assistant/OpenHab)
        _val=${aPrevReadings["$KEY"]/\{} && _val=${_val/\}} # remove the leading and trailing curly braces from the last reading
        _wuval=${aWuLastUploadTime["$KEY"]:+$((nNowTime-${aWuLastUploadTime[$KEY]}))} # time since last upload to Weather Underground
        _wuval=${_wuval:+,*LASTWU*:$_wuval}
        _msg="{*COUNT*:${aCounts["$KEY"]},*TIMEPASSED*:$((nNowTime-${aLastReceivedTime[$KEY]})),*TIMEPREV*:$((nNowTime-${aPrevReceivedTime[$KEY]})),*BAND*:${aBands["$KEY"]}$_wuval,${_val//\"/*}}"
        cMqttStarred /readings/$KEY "$_msg"
        dbg READING "$KEY  $_msg"
    done

    for KEY in "${!aPrevId[@]}" ; do
        # _val=${aPrevIds["$KEY"]}
        _msg="{*model_ident*=*$KEY*,*value*:*${aPrevId["$KEY"]}*}"
        cMqttStarred "ids/$KEY" "$_msg"
        dbg ID "$KEY  $_msg"
    done

    if ifVerbose && false ; then
        for KEY in $( declare -p | awk '$0 ~ "^declare -A" && $3 ~ "^a" { gsub(/=.*/, "", $3); print $3 }' ) ; do
            _val=$(declare -p "$KEY" | cut -d= -f2- | tr -c -d "=" | wc -c )
            dbg ARRAY "$KEY($_val)"
            cMqttStarred array "$KEY($_val)"
        done
    fi

    _msg="Signal VTALRM: logged last MQTT messages from ${#aPrevReadings[@]} sensors and ${#aDewpointsCalc[@]} dewpoint calcs."
    log "$sName $_msg"
    cMqttLog "{*event*:*debug*,*message*:*$_msg*}"
    cMqttState
    declare -i _delta=nNowTime-nTimeStamp
    if (( _delta > nRestartIfNoSeconds )) ; then # no radio event has been received for more than x hours, will restart...
        cMqttLog "{*event*:*exiting*,*message*:*no radio event received for $((_delta/60)) minutes, assuming fail*}"
        exit 12 # possibly restart the whole script, if systemd allows it
    fi
  }
trap "trap_vtalrm" VTALRM || :

trap_other() {   # other signals: log appearance of other signals (see $aSignalsOther below)
    _msg="received other signal ..."
    log "$sName $_msg"
    cMqttLog "{*event*:*debug*,*message*:*$_msg*}"
  }
trap 'trap_other' "${aSignalsOther[@]}" || : # STOP TSTP CONT HUP QUIT ABRT PIPE TERM

# trap_usr1() {   # dont reduce the number of MQTT messages
#     bEveryMessage=$( ((bEveryMessage)) || e1 ) # toggle chatter
#     _msg="Signal USR1: toggled bEveryMessage to ${bEveryMessage:-no}"
#     log "$sName $_msg"
#     cMqttLog "{*event*:*debug*,*message*:*$_msg*}"
#   }
# trap 'trap_usr1' USR1 || :

trap_usr1() {   # send USR1 to rtl_433 process to make it hop to the next frequency
    _msg="Signal USR1: request rtl_433 (PID=$_pidrtl) to hop from current band=${sBand:-UNSET}."
    if [[ $_pidrtl ]] ; then
        kill -USR1 "$_pidrtl" || _msg+=" FAILED ($?)"
    fi
    log "$sName $_msg"
    cMqttLog "{*event*:*debug*,*message*:*$_msg*}"
    trap 'trap_usr1' USR1
  }
trap 'trap_usr1' USR1 || :

trap_term() {   # TERM: log appearance of TERM signal (esp. when being stopped by systemd)
    _msg="received SIGTERM (INVOCATION_ID=$INVOCATION_ID)..."
    log "$sName $_msg"
    [[ $NOTIFY_SOCKET ]] && systemd-notify --status="$_msg. Exiting." --pid=$$ --no-block # notify systemd about the shutdown
    cMqttLog "{*event*:*debug*,*message*:*$_msg*}"
    exit 0
  }
trap 'trap_term' "TERM"

[[ $* =~ ^y ]] && trap_exit && trap_int && trap_trap && trap_usr1 && trap_usr2 && trap_term && trap_vtalrm && trap_other # fake call of all trap functions to avoid shellcheck warnings about non-reachable code

while read -r data <&"${COPROC[0]}" ; _rc=$? ; (( _rc==0  || _rc==27 || ( bVerbose && _rc==1111 ) ))      # ... and go through the loop
do
    # FIXME: data should be cleaned from any suspicous characters sequences as early as possible for security reasons - an extra jq invocation might be worth this...

    _beginPid="" # support debugging/counting/optimizing number of processes started in within the loop

    nLoops+=1
    dbg2 DATAM1 "$data"
    # convert  msg type "SDR: Tuned to 868.300MHz." to "{"center_frequency":868300000}" (JSON) to be processed further down
    if [[ $data =~ :.\"Tuned.to.([0-9.]+)MHz(, sampling at ([0-9]+))? ]] ; then
        # matches: {"time" : "2026-11-28 12:11:12", "src" : "SDR", "lvl" : 5, "msg" : "Tuned to 433.910MHz, sampling at 250000 S/s."}
        # However: ", sampling at 250000 S/s." is new in rtl433 and therefor must be optional.
        # data="{\"center_frequency\":${BASH_REMATCH[1]},\"BAND\":$(cMapFreqToBand "${BASH_REMATCH[1]}")}"
        if [[ -n ${BASH_REMATCH[3]} ]] ; then
            data="{\"center_frequency\":${BASH_REMATCH[1]},\"sample_rate\":${BASH_REMATCH[3]}}"
        else
            data="{\"center_frequency\":${BASH_REMATCH[1]}}"
        fi
        dbg2 TUNE "$data"
    elif [[ $data =~ ^SDR:.Tuned.to.([0-9]*\.[0-9]*)MHz ]] ; then
        # SDR: Tuned to 868.300MHz.   # .... older, former variant of log message
        # convert  msg type "SDR: Tuned to 868.300MHz." to "{"center_frequency":868300000}" (JSON) to be processed further down
        # data="{\"center_frequency\":${BASH_REMATCH[1]}${BASH_REMATCH[2]}000,\"BAND\":$(cMapFreqToBand "${BASH_REMATCH[1]}")}"
        data="{\"center_frequency\":${BASH_REMATCH[1]}${BASH_REMATCH[2]}000}"
    elif [[ $data =~ ^rtlsdr_set_center_freq.([0-9\.]*) ]] ; then
        # convert older, former msg type "rtlsdr_set_center_freq 868300000 = 0" to "{"center_frequency":868300000}" (JSON) to be processed further down
        # data="{\"center_frequency\":${BASH_REMATCH[1]},\"BAND\":$(cMapFreqToBand "${BASH_REMATCH[1]}")}"
        data="{\"center_frequency\":${BASH_REMATCH[1]}}"
    elif [[ $data =~ ^"Sample rate set to ([0-9]+)" ]] ; then
        # convert msg type "Sample rate set to 2.*" to "{"sample_rate":2.*}" (JSON) to be processed further down
        data="{\"sample_rate\":${BASH_REMATCH[1]}}"
    elif [[ $data =~ ^[^{] ]] ; then # transform any non-JSON line (= JSON line starting with "{"), e.g. from rtl_433 debugging/error output
        data=${data#\*\*\* } # Remove any leading stars "*** "
        if [[ $bMoreVerbose && $data =~ ^"Allocating " ]] ; then # "Allocating 15 zero-copy buffers"
            cMqttLog "{*event*:*debug*,*message*:*${data//\*/+}*}" # convert it to a simple JSON msg
        elif [[ $data =~ ^"Please increase your allowed usbfs buffer "|^"usb"|^"No supported devices " ]] ; then
            dbg WARNING "$data"
            cMqttLog "{*event*:*error*,*host*:*$sHostname*,*message*:*${data//\*/+}*}" # log a simple JSON msg
            ifVerbose && [[ $data =~ ^"usb_claim_interface error -6" ]] && [[ -t 1 ]] && dbg WARNING "Will killall $rtl433_command" && killall -vw "$rtl433_command"
        fi
        dbg NONJSON "$data"
        log "Non-JSON: $data"
        continue
    elif ! [[ $data ]] ; then
        dbg EMPTYLINE.
        continue # skip empty lines quietly and early
    fi
    # dbg2 DATAM2 "$data"
    # cPidDelta 0ED
    if cHasJsonKey center_frequency || cHasJsonKey src ; then
        data=${data//\" : /\":}  # beautify a bit, i.e. removing extra spaces
        cHasJsonKey center_frequency && _freq=$(cExtractJsonVal center_frequency) && sBand=$(cMapFreqToBand "$_freq") # formerly: sBand="$( jq -r '.center_frequency / 1000000 | floor  // empty' <<< "$data" )"
        _msg=$(cExtractJsonVal msg)
        [[ $(cExtractJsonVal src) == SDR ]] && [[ $_msg =~ ^Tuned\ to\ ([0-9]*)\. ]] && sBand=${BASH_REMATCH[1]} #FIXME FIXME
        basetopic="$sRtlPrefix/${sBand:-999}"
        # sLastTuneTime=$(cExtractJsonVal time)
        cDeleteJsonKeys time
        if [[ $_msg == "Time expired, exiting!" ]] ; then # rtl_433 was configured to exit regularly, e.g. with option -T nnnnn
            bPlannedTermination=y
            cMqttLog "{*event*:*debug*,*message*:*${_msg}*,*BAND*:${sBand:-null}}"
        elif ifVerbose ; then
            data=${data/#\{ \"/{} # remove leading space immediately after the opening curly brace in JSON
            cEchoIfNotDuplicate "INFOMSG: $data"
            if [[ $data == "$sLastTuneMessage" ]] && (( bRewrite && ! bEveryMessage )) ; then
                dbg DUPLICATETUNE "$data"
                continue # ignore a duplicate tune message
            fi
            sLastTuneMessage=$data
            _freqs=$(cExtractJsonVal frequencies) && cDeleteSimpleJsonKey "frequencies" && : "${_freqs}"
            cMqttLog "{*event*:*debug*,*message*:${data//\"/*},*BAND*:${sBand:-null}}"
        fi
        nLastTuneMessage=$(cDate %s) # introduce a delay from 0 to to 1 second for reducing race conditions after a freq hop
        continue
    fi
    if ifVerbose ; then
        [[ $datacopy != "$data" ]] && { printf '=%.0s' {1..42}; printf '\n'; } && datacopy=$data
        # output it nicely, either as formatted JSON or colored with GREPC
        jq -c . <<< "$data" 1>/dev/null 2>&1 && jq -c . <<< "$data" || GREP_COLORS=$green GREPC ':[^,}]*' <<< "${data// : /:}"
        # ((bMoreVerbose)) && cMqttStarred raw "${data//\"/*}"
    fi
    data=${data//\" : /\":} # remove any space around (hopefully JSON-like) colons
    nReceivedCount+=1

    # EXPERIMENTAL: skip a message also if it occurs in the same second as the previous tune message
    if [[ $nLastTuneMessage == $(cDate %s) ]] && ! cHasJsonKey frames ; then
        dbg TOOEARLY "$data"
        nSuppressedCount+=1
        continue
    fi

    # cPidDelta 1ST

    _time=$(cExtractJsonVal time)  # ;  _time="2021-11-01 03:05:07"
    # declare +i n # avoid octal interpretation of any leading zeroes
    # cPidDelta AAA
    n=${_time:(-8):2} && nHour=${n#0}
    n=${_time:(-5):2} && nMinute=${n#0}
    n=${_time:(-2):2} && nSecond=${n#0}
    _delkeys="${aSuppressAttrs[*]}"
    [[ ! $fReplayfile ]] && _delkeys="time $_delkeys"
    ((bMoreVerbose)) && cEchoIfNotDuplicate "PREPROCESSED: $data"
    channel=$( ! cExtractJsonVal channel && [[ $fReplayfile ]] && echo "$channel" ) # when replaying preserve the channel as long as there is no channel in the JSON
    protocol=$(cExtractJsonVal -p protocol) && protocol=${protocol//[^A-Za-z 0-9]} # Avoid arbitrary command execution vulnerability in indexes for arrays
    id=$( ! cExtractJsonVal id && [[ $fReplayfile ]] && echo "$id" ) # when replaying preserve the previous id as long as there is no id in the JSON
    model="" && { cHasJsonKey model || cHasJsonKey since ; } && model=$(cExtractJsonVal model)
    model_ident=""
    topicext=DEBUG
    if [[ $model ]] ; then
        if [[ $sProtExcludes && $protocol =~ ^$sProtExcludes ]] ; then
            dbg EXCLUDING "$protocol"
            nSuppressedCount+=1
            continue
        fi
        [[ ! $id ]] && id=$(cExtractJsonVal address) # address might be an unique alternative to id under some circumstances, still to TEST ! (FIXME)
        id=${id//[^A-Za-z0-9_]} # remove any special (e.g. arithmetic) characters to prevent arbitrary command execution vulnerability in indexes for arrays
        channel=${channel//[^A-Za-z0-9_]} # sanitize channel too
        if (( bPreferIdOverChannel )) ; then
            ident=${id:-$channel} # prefer "id" (or "address") over "channel" as the identifier for the sensor instance.
            model_ident=${model}${ident:+_$ident}
            model_ident_base="$model_ident"
            dbg HELLO helo "Identified $model_ident with id=$id and channel=$channel, model_ident_base=$model_ident_base"
        elif [[ $channel ]] ; then
            ident=${channel}
            model_ident=${model}${ident:+_$ident}
            model_ident_base="$model_ident"

            if (( ${aSensorToAddIds[$model_ident]} )) ; then
                _bAddIdToTopic=1
                model_ident=${model_ident}${id:+_$id}
                : dbg ADDID "Also added $id to MQTT topic as in $model_ident"
            else
                if [[ ${aPrevId[$model_ident]} == "$id," ]] ; then # remove the id from the JSON only if it is the same as the previous ID for this model and no other id appeared yet
                    _delkeys+=" id"
                else
                    if ! [[ ${aPrevId[$model_ident]} =~ "$id," ]] ; then # append current id separated by a comma if it is a really new different one not seen yet
                        # in an ideal radio environment the id should be unique for each sensor and channel, but in reality it might not be the case
                        # so keep the id in the JSON if this is discovered
                        # alternative: use option -j
                        dbg ADDID "Found new id $id for $model_ident"
                        [[ ${aPrevId[$model_ident]} ]] && cMqttLog "{*event*:*duplicateid*,*message*:* NEW=$id  previous=${aPrevId[$model_ident]}*}"
                        aPrevId[$model_ident]="${aPrevId[$model_ident]}$id,"
                    else
                        dbg ADDID "Might add $id to $model_ident to disambiguate: bAddIdToTopicIfNecessary=$bAddIdToTopicIfNecessary (prev=${aPrevId[$model_ident]})"
                        (( bAddIdToTopicIfNecessary )) && _bAddIdToTopic=1 # add the id to the topic, too.
                    fi
                fi
            fi
        elif [[ $id ]] ; then # fallback to id if any
            ident=${id}
            model_ident=${model}${ident:+_$ident}
            model_ident_base="$model_ident"
            if ! [[ ${aPrevId[$model_ident]} =~ "$id," ]] ; then # newly discovered id
                aPrevId[$model_ident]="${aPrevId[$model_ident]}$id,"
            else
                _delkeys+=" id" # remove the known id from the JSON
            fi
        else # no channel, no id
            ident=""
            model_ident=${model}${ident:+_$ident}
            model_ident_base="$model_ident"
        fi
    fi
    rssi=$( cExtractJsonVal -n rssi )
    vTemperature="" && nTemperature10="" && nTemperature10Diff="" && temperatureF=""
    _val="$( cExtractJsonVal -n temperature_C || cExtractJsonVal -n temperature || cExtractJsonVal -n temperature )" && vTemperature=$_val && _val=$(cMult10 "$_val") &&
        nTemperature10=${_val/.*} &&
        : echo 1 "model_ident=$model_ident" &&
        : echo 2 "${aEarlierTemperVals10[$model_ident]}" &&
        (( nTemperature10Diff=nTemperature10 - ${aEarlierTemperVals10[$model_ident]:-0} )) # used later
    vHumidity=$( cExtractJsonVal -p humidity )
    # if vHumidity begins with a zero or a dot, multiply it by 100
    #    [[ $vHumidity ]] && vHumidity=1.0 # for debugging
    # if vhumidity begins with a dot, add a zero in front of it
    [[ $vHumidity =~ ^\. ]] && vHumidity="0$vHumidity"

    bHumidityScaled=""
    [[ $vHumidity =~ ^(0|0\.[0-9]*|1|1\.0*)$ ]] && vHumidity=$(cMult10 $(cMult10 "$vHumidity")) &&
            bHumidityScaled=1 && dbg HUMIDITY "$vHumidity was scaled to 0 to 100"
    nHumidity=${vHumidity/.[0-9]*}
    # vSetPoint="$( cExtractJsonVal -n setpoint_C) || $( cExtractJsonVal -n setpoint_F)"
    type=$( cExtractJsonVal type ) # typically type=TPMS, if present at all
    if cHasJsonKey freq ; then
        sBand=$( cMapFreqToBand "$(cExtractJsonVal -p freq)" )
    else
        cHasJsonKey BAND && sBand=$(cExtractJsonVal -p BAND)
    fi
    aBands[${model_ident:-OTHER}]=$sBand
    [[ $sBand ]] && basetopic="$sRtlPrefix/$sBand"
    log "$data"

    [[ ! $bVerbose && ! $model_ident =~ $sSensorMatch ]] && : not verbose, skipping early && nSuppressedCount+=1 && continue # skip unwanted readings (regexp) early (if not verbose)
    # cPidDelta 2ND

    if [[ $model_ident ]] ; then
        if ! ((bRewrite)) ; then
            : no rewriting, only removing unwanted keys...
            cDeleteJsonKeys "$_delkeys"
        else  # Clean the line from less interesting information...
            : Rewrite and clean the line from less interesting information...
            # sample: {"id":20,"channel":1,"battery_ok":1,"temperature":18,"humidity":55,"mod":"ASK","freq":433.931,"rssi":-0.261,"snr":24.03,"noise":-24.291}
            _delkeys+=" mod snr noise mic" && (( ! bVerbose || ! bQuiet  )) && _delkeys+=" freq freq1 freq2" # other stuff: subtype channel
            [[ ${aPrevReadings[$model_ident]} && ( -z $nTemperature10 || $nTemperature10 -lt 500 ) ]] && _delkeys+=" model protocol rssi${id:+ channel}" # remove protocol after first sight  and when not unusual
            [[ $(cExtractJsonVal "test") == "No" ]] && delkeys+="test"
            dbg2 DELETEKEYS "$_delkeys" 
            cDeleteJsonKeys "$_delkeys"
            cRemoveQuotesFromNumbers
            _dewpoint_c="$( cExtractJsonVal -n dewpoint_C )" && [[ $_dewpoint_c ]] && cAddJsonKeyVal dewpoint "$( cRound "$_dewpoint_c" )"

            if [[ $vTemperature ]] ; then
                # Fahrenheit = Celsius * 9/5 + 32, Fahrenheit = Celsius * 9/5 + 32
                (( ${#aWuUrls[$model_ident]} > 0 )) && temperatureF=$(cDiv10 "$((nTemperature10 * 9 / 5 + 320))" ) # calculate Fahrenheits only if needed later
                if ((bRewrite)) ; then
                    # _val=$(( ( nTemperature10 + sMeteoRoundTo/2 ) / sMeteoRoundTo * sMeteoRoundTo )) && _val=$( cDiv10 $_val ) # round to 0.x °C
                    _val=$( cRound $(cDiv10 "$nTemperature10") ) # round to 0.x °C
                    cDeleteSimpleJsonKey temperature && cAddJsonKeyVal temperature "$_val"
                    cDeleteSimpleJsonKey temperature_C
                    _val=$(cMult10 "$_val")
                    nTemperature10=${_val/.*}
                fi
            fi
            if [[ $vHumidity ]] ; then
                if ((bRewrite)) ; then
                    nHumidity=${vHumidity/.[0-9]*}
                    if (( nHumidity < 98 )) ; then
                        _val=$( cRound "$vHumidity" 4 ) # round to 4 * 0.x %
                        nHumidity=${_val/.[0-9]*}
                    fi
                    # FIXME: BREAKING change should have dedicated option when adding 0. in front of $nHumidity (i.e. divide by 100) - OpenHAB 4 likes a dimension-less percentage value to be in the range 0.0...1.0 :
                    if cDeleteSimpleJsonKey humidity ; then
                        if ((bHumidityScaled || bRewriteMore)) ; then
                            # FIXME: removed temporrarly cAddJsonKeyVal humidity "$( (( nHumidity == 100 )) && printf 1 || printf "0.%2.2d" "$nHumidity" )"
                            cAddJsonKeyVal humidity "$nHumidity"
                        else
                            cAddJsonKeyVal humidity "$nHumidity"
                        fi
                    fi
                fi
            fi
            [[ $vTemperature && ! $vHumidity ]] && dbg2 DEBUG1 "$data" 1>&2 && cMqttStarred "$basetopic/$topicext" "$data" && [[ $sDoLog == dir ]] && echo "$(cDate "%d %H:%M:%S") $data" >> "$dModel/${sBand}_$model_ident"

            if ((bRewriteMore)) ; then
                # dbg2 "DELETE" "JSON keys test transmit...."
                cDeleteJsonKeys "transmit test"
                _k=$( cHasJsonKey "unknown.*" ) && [[ $(cExtractJsonVal "$_k") == 0 ]] && cDeleteSimpleJsonKey "$_k" # delete first key "unknown* == 0"
                (( bSkipLine = nHumidity > 100 || nHumidity < 0 || nTemperature10 < -300 ))  # sanitize=skip non-plausible readings
            fi
            # [[ $vTemperature && ! $vHumidity ]] && dbg2 DEBUG2 "$data" 1>&2 && cMqttStarred "$basetopic/$topicext" "$data" && [[ $sDoLog == dir ]] && echo "$(cDate "%d %H:%M:%S") $data" >> "$dModel/${sBand}_$model_ident"
            ifVerbose && ! cHasJsonKey BAND && cAddJsonKeyVal BAND "$sBand"  # add BAND here to ensure it also goes into the logfile for all data lines
            (( bRetained )) && cAddJsonKeyVal HOUR $nHour # Append the HOUR value explicitly if readings are to be sent retained
            [[ $sDoLog == dir ]] && echo "$(cDate "%d %H:%M:%S") $data" >> "$dModel/${sBand}_$model_ident"
        fi
        vPressure_kPa=$(       cExtractJsonVal -p pressure_kPa)# cAssureJsonVal pressure_kPa "<= 9999", at least match a number
        _bHasParts25=$(   [[ $(cExtractJsonVal -p pm2_5_ug_m3     ) ]] && e1 ) # e.g. "pm2_5_ug_m3":0, "estimated_pm10_0_ug_m3":0
        _bHasParts10=$(   [[ $(cExtractJsonVal -p estimated_pm10_0_ug_m3 ) ]] && e1 ) # e.g. "pm2_5_ug_m3":0, "estimated_pm10_0_ug_m3":0
        _sHasRain=$(           cHasJsonKey -k "rain_.*m" )
        _bHasWindAvgKmh=$([[ $(cExtractJsonVal -p wind_avg_km_h) ]] && e1 )
        _bHasWindAvgMs=$( [[ $(cExtractJsonVal -p wind_avg_m_s ) ]] && e1 )
        _bHasWindMaxMs=$( [[ $(cExtractJsonVal -p wind_max_m_s ) ]] && e1 )
        _bHasWindDirDeg=$([[ $(cExtractJsonVal -p wind_dir_deg ) ]] && e1 )
        _bHasUVI=$(       [[ $(cExtractJsonVal -p uvi          ) ]] && e1 )
        _battok=$(             cExtractJsonVal -p battery_ok)
        _bHasBatteryOK=$( [[ $_battok =~ ^[01]$ ]] && e1 ) # 0=LOW;1=HIGH/OK from https://triq.org/rtl_433/DATA_FORMAT.html#common-device-data
        _bHasBatteryOKVal=$( [[ $_battok =~ ^[01]\\.[0-9]+$ ]] && e1 ) # or some value in between
        _sendmode=$(           cExtractJsonVal -p sendmode)
        _bHasSendmode=$( [[ $_sendmode =~ ^[01]$ ]] && e1 )
        _bHasBatteryV=$(  [[ $(cExtractJsonVal -n battery_V)  ]] && e1 ) # voltage, also battery_mV
        _bHasPower1=$(    [[ $(cExtractJsonVal -n power1_W)   ]] && e1 ) # power in W, also power_mW
        _bHasPower2=$(    [[ $(cExtractJsonVal -n power2_W)   ]] && e1 ) # power in W, also power_mW
        _bHasPower3=$(    [[ $(cExtractJsonVal -n power3_W)   ]] && e1 ) # power in W, also power_mW
        _bHasEnergy=$(    [[ $(cExtractJsonVal -p energy_kWh) ]] && e1 ) # energy in Wh, also energy_kWh
        _bHasButtonCode=$( [[ $(cExtractJsonVal -p button_code) ]] && e1 ) # {"protocol":312, "model":"MIC6SC2-CarRemote", "encrypted":55555555, "button_code":0, "button_str":"?", "sequence":0}
        _bHasButtonStr=$( [[ "$(cExtractJsonVal button_str)" =~ ^[^?]+$ ]] && e1 ) # non-empty string except "?"
        _bHasZone=$(   cHasJsonKey -v zone)    #   {"id":256,"control":"Limit (0)","channel":0,"zone":1}
        _bHasUnit=$(   cHasJsonKey -v unit)    #   {"id":25612,"unit":15,"learn":0,"code":"7c818f"}
        _bHasLearn=$(  cHasJsonKey -v learn)   #   {"id":25612,"unit":15,"learn":0,"code":"7c818f"}
        _bHasChannel=$(cHasJsonKey -v channel) #   {"id":256,"control":"Limit (0)","channel":0,"zone":1}
        _bHasControl=$(cHasJsonKey -v control) #   {"id":256,"control":"Limit (0)","channel":0,"zone":1}
        _bHasCmd=$(    cHasJsonKey -v cmd)
        _bHasCommand=$(cHasJsonKey -v command)
        _bHasRaw=$(    cHasJsonKey -v raw)
        _bHasValue=$(  cHasJsonKey -v value)
        _bHasData=$(   cHasJsonKey -v data)
        _bHasCounter=$(cHasJsonKey -v counter ) #  {"counter":432661,"code":"800210003e915ce000000000000000000000000000069a150fa0d0dd"}
        _bHasCode=$(   cHasJsonKey -v code  )   #  {"counter":432661,"code":"800210003e915ce000000000000000000000000000069a150fa0d0dd"}
        _bHasRssi=$(   cHasJsonKey -v rssi)
        _bHasButton="" ; _bHasButton01="" ; _bHasButtonN=""
        _s="$(cExtractJsonVal button)"  # { "protocol":3, "model":"Prologue-TH", "subtype":9, "id":16, "channel":1, "battery_ok":1, "button":0, "rssi":-6.763,"temperature":18.5,"humidity":0.255}
        if [[ $_s =~ ^[01]$ ]] ; then
            _bHasButton01=1
        elif [[ $_s =~ ^[0-9]+$ ]] ; then
            dbg BUTTONN "$_s"
            _bHasButtonN=1
        elif [[ $_s ]] ; then
            _bHasButton=1
        fi
        _bHasButtonR=$(   cHasJsonKey -v rbutton  ) #  rtl/433/Cardin-S466/00 {"dipswitch":"++---o--+","rbutton":"11R"}
        _bHasDipSwitch=$( cHasJsonKey -v dipswitch) #  rtl/433/Cardin-S466/00 {"dipswitch":"++---o--+","rbutton":"11R"}
        _bHasNewBattery=$(cHasJsonKey -v newbattery) #  {"id":13,"battery_ok":1,"newbattery":0,"temperature_C":24,"humidity":42}
        _sHasPct=$(       cHasJsonKey -k ".*_pct" ) # e.g. battery health (but: only the first key with _pct will be detected for now)
    fi

    nTimeStamp=$(cDate %s)
    _prev="${aPrevReceivedTime[${model_ident:-OTHER}]}"
    if (( _prev < nTimeStamp )) ; then # only update if the current timestamp is newer than the previous one
        aPrevReceivedTime[${model_ident:-OTHER}]="${_prev:-$nTimeStamp}" # remember time of previous reception, initialize if not yet set
        aLastReceivedTime[${model_ident:-OTHER}]=$nTimeStamp
    fi

    if ((bSkipLine)) ; then # skip line, e.g. if it is not plausible
        dbg SKIPPING "$data"
        bSkipLine=0
        nSuppressedCount+=1
        continue
    elif ! [[ $model_ident ]] ; then # probably a stats message
        dbg "model_ident is empty"
         ifVerbose && data=${data//\" : /\":} && cEchoIfNotDuplicate "STATS: $data" && cMqttStarred stats "${data//\"/*}" # ... publish stats values (from "-M stats" option)
    elif (( bAlways || nTimeStamp > nTimeStampPrev+nMinSecondsOther )) || ! cEqualJson "$data" "$sDataPrev" "freq rssi"; then
        : "relevant, not super-recent change to previous signal - ignore freq+rssi changes, sMeteoRoundTo=$sMeteoRoundTo"
        if  ifVerbose ; then
            (( bRewrite && bMoreVerbose && ! bQuiet )) && cEchoIfNotDuplicate "CLEANED: $model_ident=$( GREPC '.*' <<< "$data")" # resulting message for MQTT
            ! [[ $model_ident =~ $sSensorMatch ]] && continue # however, skip if no fit
        fi

        sDataPrev=$data
        nTimeStampPrev=$nTimeStamp # support ignoring any incoming duplicates within a few seconds
        sReadPrev=${aPrevReadings[$model_ident]}
        sReadPrevS=${aSecondPrevReadings[$model_ident]}
        aPrevReadings[$model_ident]=$data ; : "model_ident=$model_ident , now ${#aPrevReadings[@]} sensors"
        (( aCounts[$model_ident]++ )) # ... += ... doesn't work numerically in assignments for array elements

        sDelta=""
        if [[ $vTemperature ]] ; then
            ((_diff = nTemperature10 - ${aEarlierTemperVals10[$model_ident]:-0}))
            if [[ -z ${aEarlierTemperVals10[$model_ident]} ]] ; then
                sDelta=NEW
                aEarlierTemperTime[$model_ident]=$nTimeStamp
                aEarlierTemperVals10[$model_ident]=$nTemperature10
            elif (( nTimeStamp > ${aEarlierTemperTime[$model_ident]} + nTimeMinDelta && ( _diff > sMeteoRoundTo || _diff < -sMeteoRoundTo ) )) ; then
                sDelta="$( (( _diff > 0 )) && printf "INCR(" || printf "DESC(" ; cDiv10 $_diff )"")"
                aEarlierTemperTime[$model_ident]=$nTimeStamp
                aEarlierTemperVals10[$model_ident]=$nTemperature10
            else
                : "not enough value change: aEarlierTemperVals10[$model_ident]=${aEarlierTemperVals10[$model_ident]}, nTimeStamp=$nTimeStamp (vs ${aEarlierTemperTime[$model_ident]})"
                sDelta=0
            fi
            (( bLogTempHumidity )) && cLogVal "$model_ident" temperature "$vTemperature"
        fi
        if [[ $vHumidity ]] ; then
            ((_diff = nHumidity - ${aEarlierHumidVals[$model_ident]:-0}))
            if ! (( ${aEarlierHumidTime[$model_ident]} )) ; then
                sDelta="${sDelta:+$sDelta:}NEW"
                aEarlierHumidTime[$model_ident]=$nTimeStamp && aEarlierHumidVals[$model_ident]=$nHumidity && : "aEarlierHumidVals[$model_ident] initialized"
            elif (( nTimeStamp > ${aEarlierHumidTime[$model_ident]} + nTimeMinDelta && ( _diff > (sMeteoRoundTo*4/10) || _diff < -(sMeteoRoundTo*4/10) ) )) ; then
                sDelta="${sDelta:+$sDelta:}$( (( _diff>0 )) && printf "INCR" || printf "DESC" )($_diff)"
                aEarlierHumidTime[$model_ident]=$nTimeStamp && aEarlierHumidVals[$model_ident]=$nHumidity && : "aEarlierHumidVals[$model_ident] changed"
            else
                : "not enough change, aEarlierHumidVals[$model_ident]=${aEarlierHumidVals[$model_ident]}, nTimeStamp=$nTimeStamp (vs ${aEarlierHumidTime[$model_ident]})"
                sDelta="${sDelta:+$sDelta:}0"
            fi
            (( bLogTempHumidity )) && cLogVal "$model_ident" humidity "$vHumidity"
        fi
        dbg2 SDELTA "$sDelta"

        if (( bMoreVerbose && ! bQuiet )) ; then
            _prefix="SAME:  "  &&  ! cEqualJson "${aPrevReadings[$model_ident]}" "$sReadPrev" "freq freq1 freq2 rssi" && _prefix="CHANGE(${#aPrevReadings[@]}):"
            # grep expressen was: '^[^/]*|/'
            { echo "$_prefix $model_ident" ; echo "$sReadPrev" ; echo "${aPrevReadings[$model_ident]}" ; } | GREPC '[ {].*'
        fi
        nMinSeconds=$(( ( (bAlways || ${#vTemperature} || ${#vHumidity} ) && (nMinSecondsWeather>nMinSecondsOther) ) ? nMinSecondsWeather : nMinSecondsOther ))
        _ignore_keys="freq freq1 freq2 rssi snr noise" # keys to ignore when comparing two readings
        _IsDiff=$(  ! cEqualJson "$data" "$sReadPrev"  "$_ignore_keys" > /dev/null && e1 ) # determine whether any raw data has changed, ignoring non-important values
        _IsDiff2=$( ! cEqualJson "$data" "$sReadPrevS" "$_ignore_keys" > /dev/null && e1 ) # determine whether raw data has changed compared to second last readings
        _IsDiff3=$( (( _IsDiff && _IsDiff2 )) &&
                    ! cEqualJson "$sReadPrev" "$sReadPrevS" "$_ignore_keys" > /dev/null && e1 ) # FIXME: This could be optimized by caching values
        dbg ISDIFF "_IsDiff=$_IsDiff/$_IsDiff2/$_IsDiff2, PREV=$sReadPrev, DATA=$data"
        if (( _IsDiff || bMoreVerbose )) ; then
            if (( _IsDiff2 )) ; then
                if (( _IsDiff3 )) ; then
                    (( nMinSeconds = nMinSeconds/6 + 1 )) && : different from last and second last time, and these both different, too.
                else
                    (( nMinSeconds = nMinSeconds/4 + 1 )) && : different only from second last time
                fi
            else
                (( nMinSeconds = nMinSeconds/2 + 1 )) && : different only from last time
            fi
        fi

        ((_bAnnounceReady = bAnnounceHass && ! ${aAnnounced["$model_ident"]:-0} && ${aCounts["$model_ident"]:-0} >= nMinOccurences))

        ((_nSecDelta = nTimeStamp - aLastPub[$model_ident] ))
        if ifVerbose ; then
            echo "nMinSeconds=$nMinSeconds, announceReady=$_bAnnounceReady, nTemperature10=$nTemperature10, vHumidity=$vHumidity, nHumidity=$nHumidity, hasRain=$_sHasRain, hasCmd=$_bHasCmd, hasCommand=$_bHasCommand, _bHasRaw=$_bHasRaw, hasValue=$_bHasValue, hasButton=$_bHasButton, _bHasButtonStr=$_bHasButtonStr, hasButton01=$_bHasButton01, hasButtonR=$_bHasButtonR, hasDipSwitch=$_bHasDipSwitch, hasNewBattery=$_bHasNewBattery, hasControl=$_bHasControl, hasBatteryOK=$_bHasBatteryOK, hasBatteryOKVal=$_bHasBatteryOKVal, hasBatteryV=$_bHasBatteryV"
            echo "Counts=${aCounts[$model_ident]} _nSecDelta=$_nSecDelta #aDewpointsCalc=${#aDewpointsCalc[@]}"
            (( !bMoreVerbose )) &&
                GREPC 'model_ident=[^, ]*|\{[^}]*}' <<< "model_ident=$model_ident  READ=${aPrevReadings[$model_ident]}
                PREV=$sReadPrev  PREV2=$sReadPrevS"
        fi

        # begin to construct the MQTT topic (or two)
        model="$model$([[ $type == TPMS ]] && echo "-$type" )"
        if (( bPreferIdOverChannel )) ; then
            topicext2="$model/${id:-$channel}"
            topicext="$topicext2"
        else
            topicext2="$model${channel:+/$channel}"
            topicext="$topicext2$( [[ -z $channel || $bAddIdToTopicAlways || $_bAddIdToTopic ]] && echo "${id:+/$id}" )"
        fi

        if (( _bAnnounceReady )) ; then # deal with HASS announcement need
            : Checking for announcement types - For now, only the following certain types of sensors are announced: "$vTemperature,$vHumidity,$_sHasRain,$vPressure_kPa,$_bHasCmd,$_bHasRaw,$_bHasData,$_bHasCode,$_bHasButton,$_bHasButton01,$_bHasButtonN,$_bHasButtonR,$_bHasDipSwitch,$_bHasCounter,$_bHasControl,$_bHasParts25,$_bHasParts10,$_sHasPct"
            if (( ${#vTemperature} || ${#_sHasRain} || _bHasWindMaxMs || _bHasWindAvgKmh || _bHasWindAvgMs || ${#vPressure_kPa} ||
                        _bHasCmd || _bHasCommand || _bHasRaw || _bHasValue || _bHasData ||_bHasCode || _bHasButton || _bHasButton01 || _bHasButtonN || _bHasButtonR || _bHasDipSwitch ||
                        _bHasPower1 || _bHasPower2 || _bHasPower3 || _bHasEnergy || _bHasButtonCode || _bHasSendmode ||
                        _bHasCounter || _bHasControl || _bHasParts25 || _bHasParts10 || ${#_sHasPct} )) ; then
                [[ $protocol    ]] && _name=${aProtocols["$protocol"]:-$model} || _name=$model # fallback
                # if the sensor has any one of the above attributes, announce all the attributes it has ...:
                # see also https://github.com/merbanan/rtl_433/blob/master/docs/DATA_FORMAT.md
                _modeln="${model:-GenericDevice} ${sBand}Mhz" # for the MQTT topic
                [[ $vTemperature ]]  && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Temperature"  ".temperature"   temperature # ".temperature|float|round(1)"
                [[ $vHumidity    ]]  && {
                    cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Humidity"  ".humidity"  humidity
                }
                if [[ $vTemperature  && $vHumidity && $bRewrite ]] || cHasJsonKey "dewpoint" ; then # announce (possibly calculated) dewpoint, too
                    cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Dewpoint"  ".dewpoint"   dewpoint
                fi
                cHasJsonKey setpoint_C && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "TempTarget" .setpoint_C   setpoint
                (( ${#_sHasRain} ))   && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "RainMM"        .$_sHasRain   $_sHasRain
                (( _bHasWindAvgKmh )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "WindAvgKmh"  .wind_avg_km_h wind_avg_km_h
                (( _bHasWindAvgMs  )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "WindAvgMs"   .wind_avg_m_s wind_avg_m_s
                (( _bHasWindMaxMs  )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "WindMaxMs"   .wind_max_m_s wind_max_m_s
                (( _bHasWindDirDeg )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "WindDirDeg"  .wind_dir_deg wind_dir_deg
                (( _bHasUVI        )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "UV Index"    .uvi          uvi
                [[ $vPressure_kPa  ]] && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "PressureKPa" .pressure_kPa pressure_kPa
                (( _bHasBatteryOK  )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "BatteryOK"   .battery_ok   battery_ok # https://triq.org/rtl_433/DATA_FORMAT.html#common-device-data
                (( _bHasSendmode   )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Manual Mode" .sendmode sendmode
                ((_bHasBatteryOKVal)) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Battery Percentage"   .battery_ok    batteryVal
                (( _bHasBatteryV   )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Battery Voltage"   .battery_V    voltage
                (( _bHasCmd        )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Cmd"       .cmd      cmd
                (( _bHasRaw        )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Raw"       .raw      raw
                (( _bHasPower1     )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Power1"    .power1_W  power
                (( _bHasPower2     )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Power2"    .power2_W  power
                (( _bHasPower3     )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Power3"    .power3_W  power
                (( _bHasEnergy     )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Energy"    .energy_kWh energy
                (( _bHasButtonCode )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "ButtonCode" .button_code  buttonCode
                (( _bHasButtonStr  )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "ButtonStr" "{% if value_json.button_str == 'Start' %}1{% else %}0{% endif %}" buttonStr
                (( _bHasCommand    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Command"   .command  command
                (( _bHasValue      )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Value"     .value    value
                (( _bHasData       )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Data"      .data     data
                (( _bHasRssi && bMoreVerbose)) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "RSSI"  .rssi   signal_strength # "value_json.rssi|float|round(2)"
                (( _bHasCounter    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Counter"   .counter   counter
                (( _bHasParts25    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Fine Parts"  .pm2_5_ug_m3 density25
                (( _bHasParts10    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Coarse Parts" .estimated_pm10_0_ug_m3 density10
                (( _bHasCode       )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Code"       .code     code
                (( _bHasButton     )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Button"     .button   button
                (( _bHasButton01   )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Button01"   .button   button01
                (( _bHasButtonN    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "ButtonN"    .buttonN  buttonCode
                (( _bHasButtonR    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "ButtonR"    .buttonr  button
                (( _bHasDipSwitch  )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "DipSwitch"  .dipswitch   dipswitch
                (( _bHasNewBattery )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "NewBattery" .newbattery newbattery
                (( _bHasZone       )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Zone"       .zone    zone
                (( _bHasUnit       )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Unit"       .unit    unit
                (( _bHasLearn      )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Learn"      .learn   learn
                (( _bHasChannel    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Channel"    .channel channel
                (( _bHasControl    )) && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Control"    .control control
                [[ $_sHasPct ]]       && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "${_sHasPct}" ".$_sHasPct" "$_sHasPct"
                #   [[ $sBand ]]  && cHassAnnounce "$basetopic" "${_modeln}" "$topicext" "$ident" "Freq"     ".FREQ" frequency
                if cMqttLog "{*event*:*debug*,*message*:*MQTT announce: $model_ident ($_name)*,*announced_count*:$((nAnnouncedCount+1))}" ; then
                    nAnnouncedCount+=1
                    cLogFile "" "announced=$nAnnouncedCount: $model_ident ($_name)"
                    sLastAnnounced=$model_ident
                    cMqttState
                    aAnnounced[$model_ident]=nTimeStamp   # took place, therefore don't reconsider for another announcement
                    sleep 1 # give any MQTT readers an extra second to digest the announcement
                else
                    : announcement had failed, will be retried again next time
                fi
                if (( nAnnouncedCount > 1999 )) ; then # could be a Denial of Service (DoS) attack or malfunction from RF environment
                    cHassRemoveAnnounce
                    _msg="nAnnouncedCount=$nAnnouncedCount exploded, possibly DENIAL OF SERVICE attack!"
                    log "$_msg"
                    cMqttLog "{*event*:*exiting*,*message*:*$_msg*}"
                    cLogFile "" "announced=$nAnnouncedCount: Resetting ALL."
                    nAnnouncedCount=0
                    unset aAnnounced
                    dbg ENDING "$_msg"
                    exit 11 # will restart the script if systemd configuration allows it (=default for exit code>0 ?)
                fi
            else # not a sensor we like, but something different, e.g. a ...
                cMqttLog "{*event*:*debug*,*message*:*not announced for MQTT discovery (not a sensible sensor): $model_ident*}"
                cLogFile "" "ignored sensor: $model_ident ($_name)"
                aAnnounced[$model_ident]=0 # 1 = dont reconsider for announcement
            fi
        fi
        # cPidDelta 4TH

        if (( bEveryMessage || _nSecDelta > nMinSeconds || _IsDiff || _bAnnounceReady == 1 )) || [[ $fReplayfile && ! $fReplayfile =~ MQTT: ]] ; then # rcvd data different from previous reading(s) or some time elapsed
            : "now final rewriting and then publish the reading"
            aPrevReadings[$model_ident]=$data

            if [[ $vTemperature && $nHumidity -gt 0 ]] && ! cHasJsonKey "dewpoint" && [[ ${aWuUrls[$model_ident]} || $bRewrite ]] ; then # prepare dewpoint calc, e.g. for weather upload
                cDewpoint "$vTemperature" "$vHumidity" > /dev/null
                : "vDewptc=$vDewptc, vDewptf=$vDewptf" # were set as side effects
            fi

            if ((bRewrite)) ; then # optimize (rewrite) JSON content
                # FIXME: [[ $_IsDiff || $bVerbose ]] && cAddJsonKeyVal COMPARE "s=$_nSecDelta,$_IsDiff($(longest_common_prefix -s "$sReadPrev" "$data"))"
                cAddJsonKeyVal -b BAND -n dewpoint "$vDewptc" # add dewpoint in front of the BAND key
            fi

            if [[ $temperatureF || $vHumidity ]] ; then
                dbg2 "CHECK WUPLOAD" "aWuUrls[$model_ident]=${aWuUrls[$model_ident]}, aMatchIDs[wunderground.$model_ident.$id]=${aMatchIDs[wunderground.$model_ident.$id]} , aMatchIDs[wunderground.$model_ident.]=${aMatchIDs[wunderground.$model_ident.]}"
                # ifVerbose && for key in "${!aMatchIDs[@]}"; do dbg2 UPLOAD "aMatchIDs[$key] = ${aMatchIDs[$key]}" ; done
                # ifVerbose && for key in "${!aWuUrls[@]}"  ; do dbg2 UPLOAD   "aWuUrls[$key] = ${aWuUrls[$key]}"   ; done
                if [[ ${aWuUrls[$model_ident]} && ( ${aMatchIDs[wunderground.$model_ident.$id]} || ${aMatchIDs[wunderground.$model_ident.]} ) ]] ; then 
                    # perform any Weather Underground upload
                    # wind_speed="10", # precipitation="0"
                    [[ $baromin ]] && (( baromin=$(cMult10 "$(cMult10 "$(cMult10 $vPressure_kPa)" )" ) / 3386  )) # 3.3863886666667
                    # https://blog.meteodrenthe.nl/2021/12/27/uploading-to-the-weather-underground-api/
                    # https://support.weather.com/s/article/PWS-Upload-Protocol
                    URL2="${aWuPos[$model_ident]}tempf=$temperatureF${vHumidity:+&${aWuPos[$model_ident]}&humidity=$vHumidity}${baromin:+&baromin=$baromin}${rainin:+&rainin=$rainin}${dailyrainin:+&dailyrainin=$dailyrainin}${vDewptf:+&${aWuPos[$model_ident]}dewptf=$vDewptf}"
                    retcurl="$(curl --silent "${aWuUrls[$model_ident]}&$URL2" 2>&1)" && [[ $retcurl == success ]] && nUploads+=1 && aWuLastUploadTime[$model_ident]=$nTimeStamp

                    log "WUNDERGROUND" "$URL2: $retcurl (nUploads=$nUploads, device=$model_ident)"
                    (( bMoreVerbose )) && log "WUNDERGROUND2" "${aWuUrls[$model_ident]}&$URL2"
                else
                    : "aWuUrls[$model_ident] or aMatchIDs[wunderground.$model_ident.$id] | aMatchIDs[wunderground.$model_ident.] are empty"
                fi
            fi

            if ((bRewrite)) ; then # optimize (rewrite) the JSON content
                # cAddJsonKeyVal -n rssi "$rssi" # put rssi back in
                # FIXME: [[ $_IsDiff || $bVerbose ]] && cAddJsonKeyVal COMPARE "s=$_nSecDelta,$_IsDiff($(longest_common_prefix -s "$sReadPrev" "$data"))"
                ((bMoreVerbose)) && [[ $vDewptc ]] && cAddJsonKeyVal -n DELTADEW "$vDeltaSimple"
                ! [[ $_IsDiff2 ]] && dbg "2ND" "are same."
                ((bMoreVerbose)) && cAddJsonKeyVal -n ORIGTEMP "$vTemperature" &&
                    cAddJsonKeyVal -n NOTE "${_IsDiff:+1ST($_nSecDelta/$nMinSeconds) }${_IsDiff2:+2ND(c=${aCounts[$model_ident]},s=$_nSecDelta/$nMinSeconds,IsDiff3=$_IsDiff3)}" # accept extraneous space

                aSecondPrevReadings[$model_ident]=$sReadPrev
                ((bMoreVerbose)) && cAddJsonKeyVal -n SDELTA "$sDelta"
            fi

            data="${data//\"/*}"
            # dbg IDTOO "aSensorWithoutIdToo[$model_ident_base]=${aSensorWithoutIdToo[$model_ident_base]}"
            if cMqttStarred "$basetopic/$topicext" "$data" $( (( bRetained )) && echo "-r" )  &&
                        { ! (( ${aSensorWithoutIdToo[$model_ident_base]} )) || cMqttStarred "$basetopic/$topicext2" "$data" ; } ; then
                # ... finally: published the values to the MQTT broker
                nMqttLines+=1
                aLastPub[$model_ident]=$nTimeStamp
                # if not yet announced, publish values also to .../notannounced,
                if (( bAnnounceHass && ! aAnnounced[$model_ident] )); then
                    cAddJsonKeyVal -b BEGINNING "SENSOR" "$model_ident"
                    cMqttStarred notannounced "$data"
                    # rtl/bridge/notannounced { "battery_ok":1,"temperature":10.5,"humidity":0.58,"dewpoint":2.5,"BAND":433,
                    #    "DELTADEW":0.4,"ORIGTEMP":10.700,"NOTE":"1ST(79/52) 2ND(c=2,s=79/52,IsDiff3=1)","SDELTA":"0:0"}
                fi
            else
                : "sending had failed: $?"
            fi
        else
            nSuppressedCount+=1
            dbg DUPLICATE "Suppressed duplicate from $model_ident ... (total: $nSuppressedCount)"
        fi
    else
        nSuppressedCount+=1
        dbg2 DUPLICATE "Suppressed a duplicate from $model_ident ... (total: $nSuppressedCount)"
    fi
    nReadings=${#aPrevReadings[@]}
    data="" # reset data to "" to cater for read return code <> 0 and an unchanged variable $data
    vDewptc="" ; vDewptf=""
    _bAddIdToTopic="" # reset the flag

    if (( nReadings > nPrevMax )) ; then   # a new max implies that we have a new sensor
        nPrevMax=nReadings
        _sensors="${vTemperature:+*temperature*,}${vHumidity:+*humidity*,}${vPressureKPa:+*pressure_kPa*,}${_bHasBatteryOK:+*battery_ok*,}${_bHasBatteryOKVal:+*battery_ok_VAL*,}${_sHasRain:+*$_sHasRain*,}"
        cMqttLog "{*event*:*sensor added*,*model*:*$model*,*protocol*:*$protocol*,*id*:$id,*channel*:*$channel*,*description*:*${protocol:+${aProtocols[$protocol]}}*, *sensors*:[${_sensors%,}]}"
        cMqttState
    elif (( nTimeStamp > nLastUnannouncedCheck + 60*5 )) ; then # check at most every 5 minutes
        # iterate over all announced sensors, and unannounce the ones that haven't had a reception in the last 3 hours
        dbg "Checking for unannounced sensors at $nTimeStamp, after $((nTimeStamp - nLastUnannouncedCheck)) seconds, nAnnouncedCount=$nAnnouncedCount"
        for KEY in "${!aAnnounced[@]}"; do
            ((_diff= nTimeStamp - aLastReceivedTime[$KEY] ))
            if (( _diff > nUnannouncePeriod && ${aLastReceivedTime[$KEY]:-0} && ${aAnnounced[$KEY]} )); then
                : FIXME: cHassRemoveAnnounce ${aAnnouncedTopics[$KEY]}
                aAnnounced[$KEY]=0 # set to 0 to indicate that it was unannounced
                aLastReceivedTime[$KEY]=0 # reset the last received time, so that if the sensor reappears, it will be announced again
                ((nAnnouncedCount--))
                cMqttLog "{*event*:*unannounce*,*model*:*$KEY*,*message*:*would unannounce sensor after $_diff seconds*,*announced_count*:$nAnnouncedCount}"
                cLogFile "" "announced=$nAnnouncedCount:  reduced: $KEY"
                dbg "Would Unannounce $KEY and ${aAnnouncedTopics[$KEY]}, now nAnnouncedCount=$nAnnouncedCount"
            fi
        done
        nLastUnannouncedCheck=nTimeStamp
    elif (( nTimeStamp > nLastStatusSeconds+nLogPeriodSeconds || (nMqttLines % nLogPeriodMessages)==0 )) ; then  # log the status once in a while, good heuristic in a generalized neighbourhood
        _collection="*sensorreadings*:[$(  _comma=""
            for KEY in "${!aPrevReadings[@]}"; do
                _reading=${aPrevReadings["$KEY"]/\{} && _reading=${_reading/\}} # remove leading and trailing braces
                echo -n "$_comma {*model_ident*:*$KEY*,${_reading//\"/*}}"
                _comma=","
            done
        )] "
        log "$(cExpandStarredString "$_collection")"
        cMqttState "*note*:*regular log*,*collected_sensors*:*${!aPrevReadings[*]}*, $_collection, *cacheddewpoints*:${#aDewpointsCalc[@]}"
        nLastStatusSeconds=nTimeStamp
    elif (( ${#aPrevReadings[@]} > 1000 )) ; then # assume malfunction or a DoS attack from RF env when >1000 different readings have been received
        cMqttState
        cMqttLog "{*event*:*debug*,*message*:*will reset saved values (nReadings=$nReadings,nMqttLines=$nMqttLines,nReceivedCount=$nReceivedCount)*}"
        cEmptyArrays
        nPrevMax=nPrevMax/3            # reduce it quite a bit (but not back to 0) to reduce future log message
        (( bRemoveAnnouncements )) && cHassRemoveAnnounce
    fi
    # dbg ATENDOFLOOP "nReadings=$nReadings, nMqttLines=$nMqttLines, nReceivedCount=$nReceivedCount, nAnnouncedCount=$nAnnouncedCount, nUploads=$nUploads"
done

s=1 && ! [[ $bPlannedTermination ]] && ! [[ -t 1 ]] && s=30 && (( nLoops < 2 )) && s=180 # will sleep longer on failures or if not running on a terminal to reduce launch storms

_msg="${bPlannedTermination:+Planned termination! }Read rc=$_rc from $(basename "${fReplayfile:-$rtl433_command}") ; $nLoops loops at $(cDate) ; COPROC=:${COPROC_PID:+; last data=$data;}: ; sleep=${s}s"
log "$_msg"
cMqttLog "{*event*:*endloop*,*host*:*$sHostname*,*message*:*$_msg*}"
dbg ENDING "$_msg"
[[ $fReplayfile ]] && exit 0 # replaying is finished or planned
[[ $bPlannedTermination ]] && sleep 1 && { [[ -t 1 ]] && exit 0 || exit 15 ; } # normal, planned termination of rtl_433
sleep $s
exit 14 # return 14 only for premature end of rtl_433 command
# now the exit trap function will be processed...