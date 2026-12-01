/*
    SP_fnc_init
    Called via Cfg3DEN >> EventHandlers >> SplinePlacer >> onTerrainNew.
    Fires every time the Eden Editor opens or loads a new terrain.
    Eden is already fully open at this point.
*/

// ─── Global state ─────────────────────────────────────────────────────────────
SP_settings = createHashMap;
SP_settings set ["classname",  "Land_Pipe_fence_4m_F"];
SP_settings set ["spacing",    4.0];
SP_settings set ["alignToDir", true];
SP_settings set ["snapGround", true];
SP_settings set ["resolution", 20];
SP_settings set ["previewSpacing", 2.0];     // metres between preview line points
SP_settings set ["drawDistLines",  2000];    // hide a spline (line + waypoint icons) beyond this camera distance
SP_settings set ["drawDistDots",   400];     // hide placement dots beyond this camera distance

SP_waypointClasses    = ["SP_Waypoint", "SP_WaypointGround"];
SP_splines            = createHashMap;   // key = prefix (e.g. "s1") → per-spline state HashMap
SP_activePrefix       = "s1";            // prefix for newly placed waypoints
SP_splineCounter      = 1;               // next ID number to assign
SP_needsRecovery      = true;            // fn_draw will scan for tagged objects on first frame
SP_handledEntities    = createHashMap;   // tracks already-processed entities to prevent double-fire
SP_dirty              = true;           // when true, fn_draw runs full recompute; when false, only draws
SP_dragEHs            = createHashMap;  // str obj → true (objects with Dragged3DEN registered)
SP_colorPalette       = [
    [0.2, 1.0, 0.2, 1.0],
    [0.2, 0.8, 1.0, 1.0],
    [1.0, 0.6, 0.2, 1.0],
    [1.0, 0.2, 0.8, 1.0],
    [1.0, 1.0, 0.2, 1.0]
];

// ─── Recover spline counter from existing waypoints (mission reload) ──────────
{
    private _name = (_x get3DENAttribute "name") select 0;
    if (_name regexMatch "^s\d+_\d+$") then {
        private _num = parseNumber (_name regexReplace ["^s", ""] regexReplace ["_\d+$", ""]);
        if (_num > SP_splineCounter) then { SP_splineCounter = _num; };
    };
} forEach (allMissionObjects "SP_Waypoint");
SP_activePrefix = format ["s%1", SP_splineCounter];

// ─── Draw3D event handler ─────────────────────────────────────────────────────
if (!isNil "SP_drawEH") then {
    removeMissionEventHandler ["Draw3D", SP_drawEH];
};
SP_hudHidden = false;
SP_drawEH = addMissionEventHandler ["Draw3D", {
    // Follow Eden's "hide interface" state (Backspace). Eden has no event for
    // it; BIS_fnc_3DENInterface fades its controls and reads the state from
    // the fade of the PLAY button (IDC 1023). We read the same value.
    private _play = (findDisplay 313) displayCtrl 1023;
    if (!isNull _play) then {
        private _hidden = ctrlFade _play > 0.5;
        if (_hidden isNotEqualTo SP_hudHidden) then {
            SP_hudHidden = _hidden;
            {
                private _ctrl = uiNamespace getVariable [_x, controlNull];
                if (!isNull _ctrl) then {
                    _ctrl ctrlSetFade ([0, 1] select _hidden);
                    _ctrl ctrlEnable !_hidden;
                    _ctrl ctrlCommit 0.1;
                };
            } forEach ["SP_overlayBg", "SP_overlayLabel", "SP_overlayBtn"];
        };
    };
    call SP_fnc_draw;
}];

// ─── Eden overlay (active spline indicator + New Spline button) ───────────────
// Re-create controls every init (terrain reload removes previous display children)
private _display = findDisplay 313;
if (!isNull _display) then {

    // Remove old controls and HUD key handler if they exist
    {
        private _ctrl = uiNamespace getVariable [_x, controlNull];
        if (!isNull _ctrl) then { ctrlDelete _ctrl; };
    } forEach ["SP_overlayBg", "SP_overlayLabel", "SP_overlayBtn", "SP_overlayLbl"];
    if (!isNil "SP_hudKeyEH") then {
        _display displayRemoveEventHandler ["KeyDown", SP_hudKeyEH];
        SP_hudKeyEH = nil;
    };

    // Layout uses Eden's own control classes (ctrlStatic / ctrlButton) with
    // their default font and size, on Eden's pixel grid. Since Arma 2.22 the
    // engine computes font sizes differently; custom font heights in RscText
    // got clipped. Eden's own UI renders correctly, so we use what Eden uses.
    private _gw = pixelW * pixelGrid * 0.5;              // Eden GRID_W
    private _gh = pixelH * pixelGrid * 0.5;              // Eden GRID_H
    private _h  = 5 * _gh;                               // Eden default row height
    private _bw = 5 * _gw;                               // square button
    private _w  = 25 * _gw + _bw;                        // label + button
    private _x  = safeZoneX + safeZoneW - 0.42 - _w;     // right edge stays where it was
    private _y  = safeZoneY + 0.134;

    // Background panel
    private _bg = _display ctrlCreate ["ctrlStatic", -1];
    _bg ctrlSetPosition [_x, _y, _w, _h];
    _bg ctrlSetBackgroundColor [0, 0, 0, 0.6];
    _bg ctrlCommit 0;
    uiNamespace setVariable ["SP_overlayBg", _bg];

    // Label: "Spline: sN"
    private _initColor = SP_colorPalette select ((SP_splineCounter - 1) mod count SP_colorPalette);
    private _label = _display ctrlCreate ["ctrlStatic", -1];
    _label ctrlSetPosition [_x + _gw, _y, _w - _bw - _gw, _h];
    _label ctrlSetText format ["Spline: %1", SP_activePrefix];
    _label ctrlSetTextColor _initColor;
    _label ctrlCommit 0;
    uiNamespace setVariable ["SP_overlayLabel", _label];

    // Button: [+]
    private _btn = _display ctrlCreate ["ctrlButton", -1];
    _btn ctrlSetPosition [_x + _w - _bw, _y, _bw, _h];
    _btn ctrlSetText "+";
    _btn ctrlCommit 0;
    uiNamespace setVariable ["SP_overlayBtn", _btn];

    // Button action: generate new spline ID, update label + color
    _btn ctrlAddEventHandler ["ButtonClick", {
        SP_splineCounter = SP_splineCounter + 1;
        SP_activePrefix  = format ["s%1", SP_splineCounter];

        private _color = SP_colorPalette select ((SP_splineCounter - 1) mod count SP_colorPalette);

        private _lbl = uiNamespace getVariable ["SP_overlayLabel", controlNull];
        if (!isNull _lbl) then {
            _lbl ctrlSetText format ["Spline: %1", SP_activePrefix];
            _lbl ctrlSetTextColor _color;
        };
    }];

    // Hiding with Eden's interface (Backspace) is handled in the Draw3D handler above.
};

// ─── Auto-increment waypoint names ───────────────────────────────────────────
if (!isNil "SP_entityAddedEH") then {
    remove3DENEventHandler ["OnEditableEntityAdded", SP_entityAddedEH];
};
SP_entityAddedEH = add3DENEventHandler ["OnEditableEntityAdded", {
    params ["_entity"];
    if !(_entity isEqualType objNull) exitWith {};
    if !(typeOf _entity in SP_waypointClasses) exitWith {};

    SP_dirty = true;

    // Guard against double-fire: set3DENAttribute can re-trigger OnEditableEntityAdded.
    private _key = str _entity;
    if (_key in SP_handledEntities) exitWith {};
    SP_handledEntities set [_key, true];

    // Defer one frame: Eden applies the copied name AFTER the EH fires for duplicates.
    // Reading the name after sleep 0 gives us the correct source name for Ctrl+V copies.
    [_entity] spawn {
        params ["_entity"];
        // Wait one frame so Eden can apply the copied name (for Ctrl+V duplicates).
        sleep 0;

        // Guard: fn_init may not have run yet if mission was loaded while old EH was still active
        if (isNil "SP_waypointClasses") exitWith {};

        // For duplicates: name is now the source name (e.g. "s1_03").
        // For fresh placements: it's the config default (e.g. "wp_01").
        private _currentName = (_entity get3DENAttribute "name") select 0;

        private _prefix = if (_currentName regexMatch "^s\d+_\d+$") then {
            _currentName regexReplace ["_\d+$", ""]
        } else {
            SP_activePrefix
        };

        private _allWps = allMissionObjects "SP_Waypoint";
        if !(_entity in _allWps) exitWith {};

        // Already has a valid unique name (loaded from saved mission) → don't rename.
        // Must use "if condition exitWith" form directly in spawn scope (not nested in then-block),
        // otherwise exitWith would only exit the then-block, not the spawn script.
        if (_currentName regexMatch "^s\d+_\d+$" && {
            0 == count (_allWps select {
                _x != _entity && ((_x get3DENAttribute "name") select 0) == _currentName
            })
        }) exitWith {};

        // Find highest NN already used in this prefix group.
        // Exclude _entity itself: Eden may have already assigned it a name (e.g. paste conflict
        // resolution), which would inflate the count and cause an off-by-one.
        private _existing = _allWps select { _x != _entity };
        private _maxNum = 0;
        {
            private _n = (_x get3DENAttribute "name") select 0;
            if (_n regexMatch (format ["^%1_\d+$", _prefix])) then {
                private _num = parseNumber (_n regexReplace [format ["^%1_", _prefix], ""]);
                if (_num > _maxNum) then { _maxNum = _num; };
            };
        } forEach _existing;

        private _nextNum = _maxNum + 1;
        private _pad     = if (_nextNum < 10) then [{ "0" }, { "" }];
        private _newName = format ["%1_%2%3", _prefix, _pad, _nextNum];

        _entity set3DENAttribute ["name", _newName];

        // Lift waypoint 5 m above ground so it doesn't overlap placed objects
        private _pos = getPosATL _entity;
        _entity set3DENAttribute ["position", [_pos select 0, _pos select 1, (_pos select 2) + 5]];

        // Re-dirty after rename so draw phase picks up the final name
        SP_dirty = true;
    };
}];

// ─── Mark dirty when any entity is removed ───────────────────────────────────
if (!isNil "SP_entityRemovedEH") then {
    remove3DENEventHandler ["OnEditableEntityRemoved", SP_entityRemovedEH];
};
SP_filling = false;                   // guard: suppresses dirty during fn_fill create/delete ops
SP_entityRemovedEH = add3DENEventHandler ["OnEditableEntityRemoved", {
    if (!SP_filling) then { SP_dirty = true; };
}];
