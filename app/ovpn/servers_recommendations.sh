#!/bin/bash

. /app/date.sh --source-only

#Env
JSON_FILE=/tmp/servers_recommendations.json
JSON_FILE_SERVER_COUNTRIES=/tmp/servers_countries
COUNTRIES_URL="${COUNTRIES_URL:-https://api.nordvpn.com/v1/servers/countries}"
SERVERS_URL="${SERVERS_URL:-https://api.nordvpn.com/v1/servers}"

# CITIES spreads the exit across a country's cities instead of NordVPN's recommendations, which are the
# servers nearest to the client: for us that was 20 servers in a single city, in 3 subnets, so every
# rotation landed back in the same few address blocks (2026-12-10). Each rotation picks a city
# at random, every city equally likely whatever its server count, never the one it just left, then a
# random server there under the LOAD limit. CITIES=all uses every city in COUNTRY; a comma-separated
# list ("Chicago, Dallas") limits it to those.
#
# Several proxies (a StatefulSet's pods) share the country out with CITY_SHARDS=<number of proxies>:
# proxy PROXY_INDEX takes every CITY_SHARDS-th city of the country's alphabetical city list, starting at
# its own index, so no two proxies are ever in the same city (or on the same server) at once.
pick_server_by_city() {
    local max_load="${LOAD:-75}" protocol="${PROTOCOL,,}" shards="${CITY_SHARDS:-1}" index="${PROXY_INDEX:-0}"
    local country_id previous_city="" city="" server="" fields
    if ! [[ "$shards" =~ ^[1-9][0-9]*$ && "$index" =~ ^[0-9]+$ ]] || (( index >= shards )); then
        echo "$(adddate) ERROR: PROXY_INDEX=$index must be a number below CITY_SHARDS=$shards"
        return 1
    fi
    curl -s -m 30 "$COUNTRIES_URL" -o /tmp/nordvpn_countries.json
    country_id="$(jq --arg c "${COUNTRY^^}" '.[] | select(.code == $c) | .id' /tmp/nordvpn_countries.json)"
    if [ -z "$country_id" ]; then
        echo "$(adddate) ERROR: CITIES needs COUNTRY set to a NordVPN country code (e.g. us), got '${COUNTRY}'"
        return 1
    fi
    # This proxy's share of the country's cities (all of them when it is the only proxy).
    jq --arg c "${COUNTRY^^}" --argjson n "$shards" --argjson i "$index" \
        '[.[] | select(.code == $c) | .cities[].name] | sort | to_entries | map(select(.key % $n == $i) | .value | ascii_downcase)' \
        /tmp/nordvpn_countries.json > /tmp/nordvpn_shard.json
    if (( shards > 1 )); then
        echo "$(adddate) INFO: proxy $index of $shards: $(jq length /tmp/nordvpn_shard.json) cities ($(jq -r 'join(", ")' /tmp/nordvpn_shard.json))"
    fi
    fields='fields%5Bservers.hostname%5D&fields%5Bservers.name%5D&fields%5Bservers.load%5D&fields%5Bservers.station%5D&fields%5Bservers.status%5D&fields%5Bservers.locations.country.city.name%5D'
    curl -s -m 60 "$SERVERS_URL?limit=10000&filters%5Bcountry_id%5D=$country_id&filters%5Bservers_technologies%5D%5Bidentifier%5D=openvpn_$protocol&$fields" -o $JSON_FILE
    # Online, under the load limit, in one of the wanted cities, with an OpenVPN config we can use.
    ls /app/ovpn/config/ovpn_$protocol/ | sed "s/\.$protocol\.ovpn\$//" | jq -R . | jq -s 'map({(.): true}) | add // {}' > /tmp/nordvpn_configs.json
    jq --argjson max "$max_load" --arg cities "$CITIES" --slurpfile have /tmp/nordvpn_configs.json \
        --slurpfile shard /tmp/nordvpn_shard.json '
        ($cities | ascii_downcase | split(",") | map(gsub("^\\s+|\\s+$"; "")) | map(select(length > 0))) as $want
        | [.[] | select(.status == "online" and .load < $max and $have[0][.hostname])
               | .city = .locations[0].country.city.name
               | (.city | ascii_downcase) as $c
               | select($want | any(.[]; . == "all" or . == $c))
               | select($shard[0] | any(.[]; . == $c))]' $JSON_FILE > /tmp/nordvpn_candidates.json
    [ -f /tmp/nordvpn_city ] && previous_city="$(cat /tmp/nordvpn_city)"
    # Any wanted city but the one we're leaving; that one only when it is the only city left.
    city="$(jq -r --arg prev "$previous_city" '[.[].city] | unique | map(select(. != $prev)) as $others
        | (if ($others | length) > 0 then $others else [.[] | select(. == $prev)] end) | .[]' /tmp/nordvpn_candidates.json | shuf -n 1)"
    if [ -z "$city" ]; then
        echo "$(adddate) ERROR: no online server under load $max_load in CITIES='$CITIES' ($COUNTRY, proxy $index of $shards)"
        return 1
    fi
    server="$(jq -c --arg city "$city" '.[] | select(.city == $city)' /tmp/nordvpn_candidates.json | shuf -n 1)"
    export SERVER="$(echo "$server" | jq -r .hostname)"
    export SERVERNAME="$(echo "$server" | jq -r .name) ($city)"
    export LOAD="$(echo "$server" | jq -r .load)"
    export UPDATED_AT=""
    export IP="$(echo "$server" | jq -r .station)"
    if [ -z "$SERVER" ] || [ "$SERVER" = null ]; then
        echo "$(adddate) ERROR: no server picked in $city"
        return 1
    fi
    echo "$city" > /tmp/nordvpn_city
    echo "$SERVER"
    echo "$SERVER" > /tmp/nordvpn_hostname
}

if [[ ! -v SERVER && -n "${CITIES:-}" ]]; then
    echo "$(adddate) INFO: Picking a random city from CITIES=$CITIES ($COUNTRY)"
    if ! pick_server_by_city; then
        sleep 30  # runit reruns us straight away: don't hammer the API while it's down
        return 1 2>/dev/null || exit 1
    fi

# If no server was set, choose the best
elif [[ ! -v SERVER ]]; then
    echo "$(adddate) INFO: SERVER has not been set, choosing best for you."
    QUERY_PARAM='?'
    if [ -z "$RANDOM_TOP" ]
        then
            QUERY_PARAM=$QUERY_PARAM'limit=1'
        else
            QUERY_PARAM=$QUERY_PARAM'limit='$RANDOM_TOP
    fi
    if [ -z "$COUNTRY" ]
        then 
            echo "$(adddate) INFO: No country has been set. The default will be picked by NordVPN API. If you want to use a country, please use e.g. COUNTRY=it"
            #GET fastest server based on NordVPN API
            #https://api.nordvpn.com/v1/servers/recommendations
        else
            echo "$(adddate) INFO: Your country setting will be used. This is set to: ${COUNTRY^^}"

            #Country codes will only be fetched once. You can force to get a new list to start a new container
            #This will speed up the process
            if [ -f "$JSON_FILE_SERVER_COUNTRIES" ]
                then
                    echo "$(adddate) INFO: The country codes are known, skipping"
                    export COUNTRY_CODE=$(cat $JSON_FILE_SERVER_COUNTRIES | jq '.[]  | select(.code == "'${COUNTRY^^}'") | .id')
                else 
                    echo "$(adddate) INFO: The country codes are unknown, getting country codes from API"
                    curl -s https://nordvpn.com/wp-admin/admin-ajax.php?action=servers_countries -o /tmp/servers_countries
                    export COUNTRY_CODE=$(cat $JSON_FILE_SERVER_COUNTRIES | jq '.[]  | select(.code == "'${COUNTRY^^}'") | .id')
            fi

            QUERY_PARAM=$QUERY_PARAM'&filters%5Bcountry_id%5D='$COUNTRY_CODE
    fi
    
    #Set filter based on OpenVPN with the correct protocol
    QUERY_PARAM=$QUERY_PARAM'&filters%5Bservers_technologies%5D%5Bidentifier%5D=openvpn_'$PROTOCOL

    #GET fastest server based on COUNTRY
    #https://api.nordvpn.com/v1/servers/recommendations?limit=10&filters=[country_id]=106
    curl -s $SERVER_RECOMMENDATIONS_URL$QUERY_PARAM -o $JSON_FILE

    # When rotating, don't land back on the server we just left (if there's anything else to pick).
    if [ -f /tmp/nordvpn_hostname ]; then
        previous="$(cat /tmp/nordvpn_hostname)"
        others="$(jq --arg h "$previous" '[.[] | select(.hostname != $h)]' $JSON_FILE)"
        if [ "$(echo "$others" | jq length)" -gt 0 ]; then
            echo "$others" > $JSON_FILE
        fi
    fi

    NUMBER_OF_SERVERS="$(jq length $JSON_FILE)"
    DESIRED_SERVER_NUMBER="$(shuf -i 0-$(($NUMBER_OF_SERVERS - 1)) -n 1)"

    #Set vars
    export SERVER="$(jq -r '.['$DESIRED_SERVER_NUMBER'].hostname' $JSON_FILE)"
    export SERVERNAME="$(jq -r '.['$DESIRED_SERVER_NUMBER'].name' $JSON_FILE)"
    export LOAD="$(jq -r '.['$DESIRED_SERVER_NUMBER'].load' $JSON_FILE)"
    export UPDATED_AT="$(jq -r '.['$DESIRED_SERVER_NUMBER'].updated_at' $JSON_FILE)"
    export IP="$(jq -r '.['$DESIRED_SERVER_NUMBER'].station' $JSON_FILE)"
    echo "$(jq -r '.['$DESIRED_SERVER_NUMBER'].hostname' $JSON_FILE)"
    echo "$(jq -r '.['$DESIRED_SERVER_NUMBER'].hostname' $JSON_FILE)" > /tmp/nordvpn_hostname

# Otherwise, use the server that was specified
else
    echo "$(adddate) INFO: SERVER has been set to ${SERVER^^}"
    curl --silent https://api.nordvpn.com/server | jq '.[] | select(.domain == '\"$SERVER\"')' > $JSON_FILE

    #Set vars
    export SERVERNAME="$(jq -r '.name' $JSON_FILE)"
    export LOAD=$(curl -s $SERVER_STATS_URL$SERVER | jq -r '.[]')
    export UPDATED_AT=""
    export IP="$(jq -r '.ip_address' $JSON_FILE)"
    echo "$SERVER" > /tmp/nordvpn_hostname
fi