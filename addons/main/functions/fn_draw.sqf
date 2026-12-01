/*
    SP_fnc_draw
    Called every frame via the Draw3D mission event handler.
    - Recomputes splines only when SP_dirty is true (Dragged3DEN, entity add/remove)
    - Draws stored visuals every frame (icons, lines, dots), culled by camera distance
    - Manages per-group state in SP_splines HashMap
*/

// ── Recompute when dirty (Dragged3DEN, entity add/remove, init) ──────────────
if (SP_dirty) then {
    SP_dirty = false;

    // Use shared palette from SP_colorPalette (defined in fn_init), with draw-specific alpha
    private _palette = SP_colorPalette apply { [_x select 0, _x select 1, _x select 2, 0.85] };

    // ── Recover generated objects after Play Scenario (runs once per init cycle) ─
    if (!isNil "SP_needsRecovery" && SP_needsRecovery) then {
        SP_needsRecovery = false;
        SP_splines = createHashMap;

        // Re-group recovered objects by prefix encoded in their name tag (sp_<prefix>_NNN).
        // Note: description attribute is NOT serialized to mission.sqm for regular objects,
        // so we use the name attribute as the persistent tag instead.
        {
            private _lbName = (_x get3DENAttribute "name") select 0;
            private _prefix = _lbName regexReplace ["^sp_", ""] regexReplace ["_\d+$", ""];
            if !(_prefix in SP_splines) then {
                SP_splines set [_prefix, createHashMap];
            };
            private _state = SP_splines get _prefix;
            private _objs = _state getOrDefault ["generatedObjects", []];
            _objs pushBack _x;
            _state set ["generatedObjects", _objs];
        } forEach (allMissionObjects "" select {
            ((_x get3DENAttribute "name") select 0) regexMatch "^sp_.+_\d+$"
        });

        // Sort each recovered group by numeric suffix so generatedObjects[i]
        // matches spline position i (allMissionObjects returns arbitrary order).
        {
            private _objs = _y getOrDefault ["generatedObjects", []];
            if (count _objs > 0) then {
                // Parse 1-based suffix index from each object's name
                private _pairs = _objs apply {
                    private _n = (_x get3DENAttribute "name") select 0;
                    private _idx = parseNumber (_n regexReplace ["^sp_.+_", ""]);
                    [_idx, _x]
                };

                // Build sparse array: slot = suffix-1, gaps filled with objNull
                private _maxIdx = 0;
                { if ((_x select 0) > _maxIdx) then { _maxIdx = _x select 0 }; } forEach _pairs;

                private _sparse = [];
                _sparse resize _maxIdx;
                for "_i" from 0 to (_maxIdx - 1) do { _sparse set [_i, objNull]; };
                { _sparse set [(_x select 0) - 1, _x select 1]; } forEach _pairs;

                _y set ["generatedObjects", _sparse];

                // Derive exclusion set from suffix gaps (user-deleted objects)
                private _excluded = createHashMap;
                { if (isNull _x) then { _excluded set [_forEachIndex, true]; }; } forEach _sparse;
                _y set ["excludedIndices", _excluded];
            };
        } forEach SP_splines;
    };

    // ── Collect all SP_Waypoint objects and group by prefix ──────────────────
    private _allWaypoints = allMissionObjects "SP_Waypoint";

    // Build HashMap: prefix → [sorted waypoints]
    private _groups = createHashMap;
    {
        private _name = (_x get3DENAttribute "name") select 0;
        private _prefix = if (_name regexMatch "^.+_\d+$") then {
            _name regexReplace ["_\d+$", ""]
        } else { _name };
        if !(_prefix in _groups) then {
            _groups set [_prefix, []];
        };
        (_groups get _prefix) pushBack [_name, _x];
    } forEach _allWaypoints;

    // Sort each group alphabetically by name
    {
        private _list = _y;
        _list sort true;
        _groups set [_x, _list apply { _x select 1 }];
    } forEach _groups;

    // ── Remove stale groups (prefix no longer has any waypoints) ─────────────
    {
        private _prefix = _x;
        if !(_prefix in _groups) then {
            private _state = SP_splines get _prefix;
            private _oldObjs = (_state getOrDefault ["generatedObjects", []]) select { !isNull _x };
            if (_oldObjs isNotEqualTo []) then {
                SP_filling = true;
                ["SplinePlacer Cleanup"] collect3DENHistory {
                    delete3DENEntities _oldObjs;
                };
                SP_filling = false;
            };
            SP_splines deleteAt _prefix;
        };
    } forEach (keys SP_splines);

    // ── Collect lone waypoints for draw phase ────────────────────────────────
    private _loneWaypoints = [];

    // ── Process each group ────────────────────────────────────────────────────
    {
        private _prefix     = _x;
        private _waypoints  = _y;
        private _num        = parseNumber (_prefix regexReplace ["^s", ""]);
        private _color      = _palette select ((_num - 1) mod count _palette);
        private _snapGround = (typeOf (_waypoints select 0)) == "SP_WaypointGround";

        // Register Dragged3DEN and ConnectionChanged3DEN on all waypoints so
        // future drags and sync changes set SP_dirty
        {
            private _key = str _x;
            if !(_key in SP_dragEHs) then {
                _x addEventHandler ["Dragged3DEN", { SP_dirty = true; }];
                _x addEventHandler ["ConnectionChanged3DEN", { SP_dirty = true; }];
                SP_dragEHs set [_key, true];
            };
        } forEach _waypoints;

        if (count _waypoints < 2) then {
            // Only 1 waypoint – store for draw phase but skip spline logic
            {
                _loneWaypoints pushBack [_x, _color, (_x get3DENAttribute "name") select 0];
            } forEach _waypoints;
        } else {

            // Ensure state entry exists
            if !(_prefix in SP_splines) then {
                SP_splines set [_prefix, createHashMap];
            };
            private _state = SP_splines get _prefix;

            // Store waypoints, names and color for draw phase
            _state set ["waypoints", _waypoints];
            _state set ["waypointNames", _waypoints apply { (_x get3DENAttribute "name") select 0 }];
            _state set ["color", _color];

            // ── Detect reference object (first non-waypoint sync'd to any waypoint) ─
            private _currentRef = objNull;
            {
                private _candidates = (get3DENConnections _x) select { _x isEqualType [] };
                _candidates = (_candidates select { (_x select 0) == "Sync" && (_x select 1) isEqualType objNull }) apply { _x select 1 };
                _candidates = _candidates select {
                    !(typeOf _x in SP_waypointClasses) && !isNull _x && typeOf _x != "" && typeOf _x != "EMPTY"
                };
                if (_candidates isNotEqualTo []) exitWith { _currentRef = _candidates select 0; };
            } forEach _waypoints;

            // Register Dragged3DEN and ConnectionChanged3DEN on reference object
            if (!isNull _currentRef) then {
                private _refKey = str _currentRef;
                if !(_refKey in SP_dragEHs) then {
                    _currentRef addEventHandler ["Dragged3DEN", { SP_dirty = true; }];
                    _currentRef addEventHandler ["ConnectionChanged3DEN", { SP_dirty = true; }];
                    SP_dragEHs set [_refKey, true];
                };
            };

            // Clear zombie reference
            private _cachedRef = _state getOrDefault ["cachedRefObj", objNull];
            if (typeOf _cachedRef == "" || typeOf _cachedRef == "EMPTY") then {
                _cachedRef = objNull;
                _state set ["cachedRefObj", objNull];
            };

            private _prevRefDir = _state getOrDefault ["cachedRefDir", 0];
            private _refChanged = (_currentRef isNotEqualTo _cachedRef)
                || (!isNull _currentRef && abs(getDir _currentRef - _prevRefDir) > 1.0);

            if (_refChanged) then {
                _state set ["cachedRefObj", _currentRef];
                _state set ["cachedRefDir", if (!isNull _currentRef) then { getDir _currentRef } else { 0 }];
                if (!isNull _currentRef) then {
                    [_prefix, _state, _snapGround] call SP_fnc_fill;
                };
            };

            // ── Detect distance object ──────────────────────────────────────────
            private _distObj = objNull;
            if (!isNull _currentRef) then {
                private _synced = (get3DENConnections _currentRef) select { _x isEqualType [] };
                _synced = (_synced select { (_x select 0) == "Sync" && (_x select 1) isEqualType objNull }) apply { _x select 1 };
                { if (!(typeOf _x in SP_waypointClasses) && !isNull _x && typeOf _x != "" && typeOf _x != "EMPTY") exitWith { _distObj = _x; }; } forEach _synced;
            };

            // Register Dragged3DEN and ConnectionChanged3DEN on distance object
            if (!isNull _distObj) then {
                private _distKey = str _distObj;
                if !(_distKey in SP_dragEHs) then {
                    _distObj addEventHandler ["Dragged3DEN", { SP_dirty = true; }];
                    _distObj addEventHandler ["ConnectionChanged3DEN", { SP_dirty = true; }];
                    SP_dragEHs set [_distKey, true];
                };
            };

            // ── Zombie detection: catch user-deleted generated objects ────────────
            private _generatedObjects = _state getOrDefault ["generatedObjects", []];
            private _excluded = _state getOrDefault ["excludedIndices", createHashMap];
            private _zombieFound = false;
            {
                if (!isNull _x && {typeOf _x == "" || typeOf _x == "EMPTY"}) then {
                    _generatedObjects set [_forEachIndex, objNull];
                    _excluded set [_forEachIndex, true];
                    _zombieFound = true;
                };
            } forEach _generatedObjects;
            if (_zombieFound) then {
                _state set ["generatedObjects", _generatedObjects];
                _state set ["excludedIndices", _excluded];
            };

            // ── Dirty check ────────────────────────────────────────────────────────
            private _controlPoints = _waypoints apply { (getPosASL _x) vectorAdd [0,0,-5] };
            private _cachedPositions = _state getOrDefault ["cachedPositions", []];

            private _dirty = (count _controlPoints != count _cachedPositions);
            if (!_dirty) then {
                for "_i" from 0 to (count _controlPoints - 1) do {
                    private _a = _controlPoints select _i;
                    private _b = _cachedPositions select _i;
                    if (abs((_a select 0) - (_b select 0)) > 0.01
                     || abs((_a select 1) - (_b select 1)) > 0.01
                     || abs((_a select 2) - (_b select 2)) > 0.01) exitWith {
                        _dirty = true;
                    };
                };
            };

            private _cachedDistPos = _state getOrDefault ["cachedDistObjPos", [0,0,0]];
            private _distPos = if (!isNull _distObj) then { getPosASL _distObj } else { [0,0,0] };
            if (_distPos distance _cachedDistPos > 0.05) then { _dirty = true; };

            if (_dirty) then {
                _state set ["cachedPositions", _controlPoints];
                _state set ["cachedDistObjPos", _distPos];

                private _spacing = if (!isNull _distObj) then {
                    (_currentRef distance _distObj) max 0.1
                } else {
                    (SP_settings get "spacing") max 0.1
                };
                private _resolution = SP_settings get "resolution";
                private _previewSpacing   = (SP_settings getOrDefault ["previewSpacing", 2.0]) max 0.1;
                private _previewSamples   = [_controlPoints, _previewSpacing, _resolution] call SP_fnc_sampleSpline;
                private _placementSamples = [_controlPoints, _spacing, _resolution] call SP_fnc_sampleSpline;
                _state set ["cachedPlacementSamples", _placementSamples];

                // Draw data, computed once here instead of every frame:
                // positions already in AGL (drawLine3D/drawIcon3D take AGL),
                // plus a bounding sphere for camera distance culling.
                private _lineAGL = _previewSamples apply { ASLToAGL (_x select 0) };
                private _dotsAGL = _placementSamples apply { ASLToAGL (_x select 0) };

                // sampleSpline stops at the last full spacing step, up to one
                // spacing short of the end. The spline passes through the last
                // control point, so close the line there.
                private _endAGL = ASLToAGL (_controlPoints select (count _controlPoints - 1));
                if (_lineAGL isEqualTo [] || {((_lineAGL select (count _lineAGL - 1)) distance _endAGL) > 0.01}) then {
                    _lineAGL pushBack _endAGL;
                };
                private _center  = [0,0,0];
                private _radius  = 0;
                if (_lineAGL isNotEqualTo []) then {
                    { _center = _center vectorAdd _x; } forEach _lineAGL;
                    _center = _center vectorMultiply (1 / count _lineAGL);
                    { _radius = _radius max (_center distance _x); } forEach _lineAGL;
                };
                _state set ["drawLineAGL", _lineAGL];
                _state set ["drawDotsAGL", _dotsAGL];
                _state set ["drawCenter",  _center];
                _state set ["drawRadius",  _radius];

                // Re-read after possible zombie cleanup above
                private _generatedObjects = _state getOrDefault ["generatedObjects", []];

                // Live update: move existing objects in-place if count matches
                if (count _placementSamples == count _generatedObjects && _generatedObjects isNotEqualTo []) then {
                    private _alignToDir = SP_settings get "alignToDir";
                    private _refDir = if (!isNull _currentRef) then { getDir _currentRef } else { 0 };
                    ["SplinePlacer Update"] collect3DENHistory {
                        {
                            if (isNull _x) then { continue }; // skip excluded (user-deleted) positions
                            private _sample  = _placementSamples select _forEachIndex;
                            private _posASL  = _sample select 0;
                            private _tangent = _sample select 1;
                            private _posATL  = ASLToATL _posASL;
                            if (_snapGround) then { _posATL set [2, 0]; };
                            _x set3DENAttribute ["position", _posATL];
                            if (_alignToDir) then {
                                private _h = (_tangent select 0) atan2 (_tangent select 1);
                                if (_h < 0) then { _h = _h + 360; };
                                private _pitch = 0;
                                private _bank  = 0;
                                if (!_snapGround) then {
                                    private _hDist = sqrt((_tangent select 0)^2 + (_tangent select 1)^2) max 0.0001;
                                    private _elevation = (_tangent select 2) atan2 _hDist;
                                    _pitch = -(_elevation * (_tangent select 1) / _hDist);
                                    _bank  = _elevation * (_tangent select 0) / _hDist;
                                };
                                _x set3DENAttribute ["rotation", [_pitch, _bank, (_h + _refDir + 90) % 360]];
                            };
                        } forEach _generatedObjects;
                    };
                } else {
                    // Count changed or no objects yet
                    if (!isNull _currentRef || _generatedObjects isNotEqualTo []) then {
                        [_prefix, _state, _snapGround] call SP_fnc_fill;
                    };
                };
            };

        }; // count _waypoints >= 2

    } forEach _groups;

    // Store lone waypoints globally for draw phase
    SP_loneWaypoints = _loneWaypoints;
}; // SP_dirty

// ── Draw phase (every frame from stored state) ──────────────────────────────
// Kept lean on purpose: this runs every frame, unscheduled, with no time limit.
// Positions are precomputed in AGL above; splines far from the camera are skipped.

// Eden interface hidden (Backspace) → draw nothing, like Eden's own icons.
if (SP_hudHidden) exitWith {};

private _cam       = positionCameraToWorld [0,0,0];
private _distLines = SP_settings getOrDefault ["drawDistLines", 2000];
private _distDots  = SP_settings getOrDefault ["drawDistDots", 400];

// Draw lone waypoints (groups with < 2 members)
{
    _x params ["_obj", "_color", "_name"];
    drawIcon3D [
        "\a3\ui_f\data\map\markers\nato\b_unknown.paa",
        _color,
        ASLToAGL (getPosASL _obj),
        0.5, 0.5, 0,
        _name,
        1, 0.03
    ];
} forEach (if (isNil "SP_loneWaypoints") then { [] } else { SP_loneWaypoints });

// Draw spline groups (>= 2 waypoints)
{
    private _state = _y;

    // Camera distance to the spline's bounding sphere (0 when inside it).
    // Beyond the limit the whole spline is skipped, waypoint icons included:
    // icons keep a fixed screen size and would clutter the view from far away.
    private _dist = (_cam distance (_state getOrDefault ["drawCenter", [0,0,0]]))
                  - (_state getOrDefault ["drawRadius", 0]);
    if (_dist > _distLines) then { continue };

    private _waypoints = _state getOrDefault ["waypoints", []];
    private _names     = _state getOrDefault ["waypointNames", []];
    private _color     = _state getOrDefault ["color", [1,1,1,0.85]];

    // ── Draw waypoint icons (few; live position so they follow dragging) ────
    {
        drawIcon3D [
            "\a3\ui_f\data\map\markers\nato\b_unknown.paa",
            _color,
            ASLToAGL (getPosASL _x),
            0.5, 0.5, 0,
            _names select _forEachIndex,
            1, 0.03
        ];
    } forEach _waypoints;

    // ── Draw spline preview ───────────────────────────────────────────────────
    private _pts = _state getOrDefault ["drawLineAGL", []];
    for "_i" from 1 to (count _pts - 1) do {
        drawLine3D [_pts select (_i - 1), _pts select _i, _color];
    };

    // ── Draw placement dots (only near the camera) ────────────────────────────
    if (_dist < _distDots) then {
        {
            drawIcon3D [
                "\a3\ui_f\data\map\markers\nato\n_unknown.paa",
                [1, 1, 1, 0.6],
                _x,
                0.2, 0.2, 0,
                "", 0, 0
            ];
        } forEach (_state getOrDefault ["drawDotsAGL", []]);
    };

} forEach SP_splines;
