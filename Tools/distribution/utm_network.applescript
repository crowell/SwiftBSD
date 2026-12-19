-- Usage: osascript Tools/distribution/utm_network.applescript "SwiftBSD"
-- Only change the two network-related fields of a stopped stock UTM QEMU VM.
-- See UTM 5.0.9's UTM.sdef, UTM Configuration Suite.
using terms from application "/Applications/UTM.app"
    on checkTarget(vmName, vmBackend, vmStatus, requestedName)
        considering case, diacriticals, hyphens, punctuation and white space
            if vmName is not requestedName then error "Use the exact VM name shown in UTM."
        end considering
        if vmBackend is not qemu then error "Expected a QEMU VM."
        if vmStatus is not stopped then error "Fully shut down the guest before changing its network."
    end checkTarget

    on networkPlan(settings)
        if (architecture of settings) is not "x86_64" then error "Expected an x86_64 console VM."
        set extraArgs to qemu additional arguments of settings
        if (count of extraArgs) is not 0 then error "Existing QEMU arguments detected. Check them in UTM."
        set adapters to network interfaces of settings
        if (count of adapters) is not 1 then error "Expected a single default network adapter."
        set nic to item 1 of adapters
        if (hardware of nic) is not "e1000" or (mode of nic) is not shared then error "Expected E1000 in Shared Network mode."
        set forwards to port forwards of nic
        if (count of forwards) is not 0 or (isolate from host of nic) is not false then error "Custom network settings detected."
        set overrides to {host interface of nic, vlan guest address of nic, vlan guest address ipv6 of nic, ¬
            vlan dhcp start address of nic, vlan dhcp end address of nic}
        repeat with optionValue in overrides
            if (contents of optionValue) is not in {"", missing value} then error "Custom interface or subnet detected."
        end repeat

        -- The MAC is the only data inserted into a QEMU argument.
        set mac to address of nic
        if (length of mac) is not 17 then error "Invalid MAC address."
        repeat with i from 1 to 17
            if i mod 3 is 0 then
                if character i of mac is not ":" then error "Invalid MAC address."
            else if character i of mac is not in "0123456789ABCDEFabcdef" then
                error "Invalid MAC address."
            end if
        end repeat
        if character 2 of mac is not in "02468ACEace" or mac is "00:00:00:00:00:00" then error "Expected a unicast MAC address."
        set deviceArg to "-device virtio-net-pci,disable-modern=on,addr=0x06,netdev=swiftbsd,mac=" & mac
        return {network interfaces:{}, qemu additional arguments:{{argument string:"-netdev user,id=swiftbsd"}, {argument string:deviceArg}}}
    end networkPlan

    on matchesPlan(settings, planned)
        set adapters to network interfaces of settings
        set actual to qemu additional arguments of settings
        set expected to qemu additional arguments of planned
        if (count of adapters) is not 0 or (count of actual) is not 2 then return false
        repeat with i from 1 to 2
            if (argument string of item i of actual) is not (argument string of item i of expected) then return false
        end repeat
        return true
    end matchesPlan
end using terms from

on run argv
    if (count of argv) is not 1 then error "Supply one UTM VM name."
    set requestedName to item 1 of argv
    tell application "/Applications/UTM.app"
        set matches to (every virtual machine whose name is requestedName)
        if requestedName is "" or (count of matches) is not 1 then error "Supply the exact name of one VM registered in UTM."
        set vm to item 1 of matches
        my checkTarget(name of vm, backend of vm, status of vm, requestedName)
        set settings to configuration of vm
        set planned to my networkPlan(settings)
        update configuration vm with planned
        -- The first read after a save can still return the old cached settings.
        repeat 20 times
            delay 0.2
            set settings to configuration of vm
            if my matchesPlan(settings, planned) then
                return "Enabled outbound NAT without forwarding ports. Start " & requestedName & " in UTM."
            end if
        end repeat
    end tell
    error "UTM did not confirm the new network. Check Network and QEMU Arguments before starting."
end run
