local mat_outline = Material("pp/vlazed/outline")

local pp_outline = CreateClientConVar("pp_vlazedoutline", "0", true, false, "Enable outlines", 0, 1)
local pp_outlineDepthThreshold = CreateClientConVar("pp_vlazedoutline_depththreshold", "0.1", true, false)
local pp_outlineScale = CreateClientConVar("pp_vlazedoutline_scale", "1", true, false)
local pp_outlineDepthNormalThreshold = CreateClientConVar("pp_vlazedoutline_depthnormalthreshold", "1.0", true, false)
local pp_outlineDepthNormalThresholdScale =
	CreateClientConVar("pp_vlazedoutline_depthnormalthresholdscale", "0.00", true, false)
local pp_outlineNormalThreshold = CreateClientConVar("pp_vlazedoutline_normalthreshold", "1.59", true, false)

local pp_outlineColorRed = CreateClientConVar("pp_vlazedoutline_r", "0", true, false)
local pp_outlineColorGreen = CreateClientConVar("pp_vlazedoutline_g", "0", true, false)
local pp_outlineColorBlue = CreateClientConVar("pp_vlazedoutline_b", "0", true, false)
local pp_outlineColorAlpha = CreateClientConVar("pp_vlazedoutline_a", "255", true, false)

local pp_outlineDebug = CreateClientConVar("pp_vlazedoutline_debug", "0", true, false)

local pp_outlineLuminanceThreshold = CreateClientConVar("pp_vlazedoutline_luminancethreshold", "2", true, false)

local pp_outlineTranslucentMask = CreateClientConVar(
	"pp_vlazedoutline_translucentmask",
	"1",
	true,
	false,
	"Mask outlines behind translucent model materials",
	0,
	1
)
local pp_outlineTranslucentMaskDistance = CreateClientConVar(
	"pp_vlazedoutline_translucentmask_distance",
	"0",
	true,
	false,
	"Maximum distance for translucent outline mask, 0 means unlimited",
	0,
	32768
)
local pp_outlineTranslucentMaskAlphaRef = CreateClientConVar(
	"pp_vlazedoutline_translucentmask_alpharef",
	"0.05",
	true,
	false,
	"Alpha test cutoff used by generated translucent outline mask materials",
	0,
	1
)


local pp_outlineBeforeTranslucent = CreateClientConVar(
	"pp_vlazedoutline_beforetranslucent",
	"1",
	true,
	false,
	"Draw the outline before translucent materials so they can occlude it",
	0,
	1
)

local STENCIL_VALUE_TRANSLUCENT = 1
local STENCIL_ALWAYS_FUNC = STENCILCOMPARISONFUNCTION_ALWAYS or STENCIL_ALWAYS
local STENCIL_NOTEQUAL_FUNC = STENCILCOMPARISONFUNCTION_NOTEQUAL or STENCIL_NOTEQUAL
local STENCIL_KEEP_OP = STENCILOPERATION_KEEP or STENCIL_KEEP
local STENCIL_REPLACE_OP = STENCILOPERATION_REPLACE or STENCIL_REPLACE
local MAX_MATERIAL_OVERRIDE_INDEX = 31

local discard_rt = GetRenderTargetEx(
	"vlazed_outline_stencil_discard_rt",
	1,
	1,
	RT_SIZE_OFFSCREEN,
	MATERIAL_RT_DEPTH_NONE,
	0,
	0,
	IMAGE_FORMAT_RGBA8888
)
local mat_no_draw = CreateMaterial("vlazed_outline_stencil_discard", "VertexLitGeneric", {
	["$model"] = "1",
	["$alphatest"] = "1",
	["$alphatestreference"] = "0.5",
	["$translucent"] = "0",
	["$nocull"] = "1",
})
mat_no_draw:SetTexture("$basetexture", discard_rt)
mat_no_draw:Recompute()

local discard_rt_cleared = false
local function ensureDiscardMaterialReady()
	if discard_rt_cleared then return end

	render.PushRenderTarget(discard_rt)
	render.OverrideAlphaWriteEnable(true, true)
	render.Clear(0, 0, 0, 0, false, false)
	render.OverrideAlphaWriteEnable(false, false)
	render.PopRenderTarget()

	discard_rt_cleared = true
end

local alpha_test_material_cache = {}
local translucent_material_cache = {}

local function materialKeyEnabled(mat, key)
	local int_value = mat:GetInt(key)
	if int_value and int_value ~= 0 then return true end

	local str_value = mat:GetString(key)
	if not str_value then return false end

	str_value = string.Trim(string.lower(str_value))
	if str_value == "" or str_value == "0" or str_value == "false" or str_value == "no" then return false end

	local num_value = tonumber(str_value)
	if num_value then return num_value ~= 0 end

	return true
end

local function materialAlphaIsTranslucent(mat)
	local alpha_value = mat:GetString("$alpha")
	if not alpha_value then return false end

	alpha_value = tonumber(alpha_value)
	return alpha_value ~= nil and alpha_value < 1
end

local function getMaterialPathForSlot(ent, slot, fallback)
	if not ent.GetSubMaterial then return fallback end

	local sub_material = ent:GetSubMaterial(slot)
	if sub_material and sub_material ~= "" then return sub_material end

	return fallback
end

local function isMaterialTranslucent(material_path)
	if not material_path or material_path == "" then return false end

	local cached = translucent_material_cache[material_path]
	if cached ~= nil then return cached end

	local mat = Material(material_path)
	if not mat or mat:IsError() then
		translucent_material_cache[material_path] = false
		return false
	end

	local shader_name = string.lower(mat:GetShader() or "")
	local is_translucent = materialKeyEnabled(mat, "$translucent")
		or materialKeyEnabled(mat, "$additive")
		or materialKeyEnabled(mat, "$vertexalpha")
		or materialKeyEnabled(mat, "$refractamount")
		or materialAlphaIsTranslucent(mat)
		or shader_name == "refract"

	translucent_material_cache[material_path] = is_translucent
	return is_translucent
end

local function getBaseTextureName(mat)
	local base_texture = mat:GetString("$basetexture")
	if base_texture and base_texture ~= "" then return base_texture end

	local texture = mat:GetTexture("$basetexture")
	if texture and texture.GetName then
		local ok, texture_name = pcall(texture.GetName, texture)
		if ok and texture_name and texture_name ~= "" then return texture_name end
	end

	return "color/white"
end

local function getAlphaTestMaskMaterial(material_path)
	local alpha_ref = math.Clamp(pp_outlineTranslucentMaskAlphaRef:GetFloat(), 0, 1)
	local cache_key = material_path .. ":" .. tostring(alpha_ref)
	local cached = alpha_test_material_cache[cache_key]
	if cached then return cached end

	local mat = Material(material_path)
	if not mat or mat:IsError() then return mat_no_draw end

	local base_texture = getBaseTextureName(mat)
	local material_name = "vlazed_outline_translucent_mask_" .. util.CRC(cache_key)
	local alpha_test_mat = CreateMaterial(material_name, "VertexLitGeneric", {
		["$basetexture"] = base_texture,
		["$model"] = "1",
		["$alphatest"] = "1",
		["$alphatestreference"] = tostring(alpha_ref),
		["$translucent"] = "0",
		["$additive"] = "0",
		["$vertexalpha"] = "0",
		["$ignorez"] = "0",
		["$nocull"] = "1",
	})

	alpha_test_mat:Recompute()
	alpha_test_material_cache[cache_key] = alpha_test_mat
	return alpha_test_mat
end

local function entityCanDrawModel(ent)
	return ent.DrawModel ~= nil and ent.GetModel ~= nil and ent:GetModel() ~= nil and ent:GetModel() ~= ""
end

local function entityWithinMaskDistance(ent)
	local max_distance = pp_outlineTranslucentMaskDistance:GetFloat()
	if max_distance <= 0 then return true end

	local ply = LocalPlayer()
	if not IsValid(ply) then return true end

	return ply:EyePos():DistToSqr(ent:WorldSpaceCenter()) <= max_distance * max_distance
end

local function getOverrideMaterialName(mat)
	if not mat or not mat.GetName then return "" end

	local ok, name = pcall(mat.GetName, mat)
	if not ok or not name or name == "" then return "" end

	return "!" .. name
end

local function drawEntityIntoTranslucentStencilWithSubMaterials(ent, materials)
	if not ent.SetSubMaterial or not ent.GetSubMaterial then return false end

	local used_override = false
	local previous_sub_materials = {}

	for i = 1, #materials do
		local slot = i - 1
		local previous_sub_material = ent:GetSubMaterial(slot) or ""
		local material_path = previous_sub_material ~= "" and previous_sub_material or materials[i]
		previous_sub_materials[slot] = previous_sub_material

		local override_mat
		if isMaterialTranslucent(material_path) then
			override_mat = getAlphaTestMaskMaterial(material_path)
			used_override = true
		else
			override_mat = mat_no_draw
		end

		local override_name = getOverrideMaterialName(override_mat)
		if override_name ~= "" then
			ent:SetSubMaterial(slot, override_name)
		end
	end

	if used_override then ent:DrawModel() end

	for slot, previous_sub_material in pairs(previous_sub_materials) do
		ent:SetSubMaterial(slot, previous_sub_material)
	end

	return used_override
end

local function drawEntityIntoTranslucentStencil(ent)
	local materials = ent:GetMaterials()
	if not materials then return false end

	if #materials > MAX_MATERIAL_OVERRIDE_INDEX + 1 then
		return drawEntityIntoTranslucentStencilWithSubMaterials(ent, materials)
	end

	local used_override = false

	for i = 1, #materials do
		local slot = i - 1
		local material_path = getMaterialPathForSlot(ent, slot, materials[i])

		if isMaterialTranslucent(material_path) then
			render.MaterialOverrideByIndex(slot, getAlphaTestMaskMaterial(material_path))
			used_override = true
		else
			render.MaterialOverrideByIndex(slot, mat_no_draw)
		end
	end

	if not used_override then
		render.MaterialOverrideByIndex(nil)
		return false
	end

	ent:DrawModel()
	render.MaterialOverrideByIndex(nil)
	return true
end

local function drawTranslucentStencilEntities()
	for _, ent in ipairs(ents.GetAll()) do
		if IsValid(ent)
			and ent ~= game.GetWorld()
			and not ent:IsDormant()
			and not ent:GetNoDraw()
			and entityCanDrawModel(ent)
			and entityWithinMaskDistance(ent)
		then
			drawEntityIntoTranslucentStencil(ent)
		end
	end
end

local function drawTranslucentMaterialStencil(already_in_3d)
	ensureDiscardMaterialReady()
	render.ClearStencil()
	render.SetStencilEnable(true)
	render.SetStencilWriteMask(255)
	render.SetStencilTestMask(255)
	render.SetStencilReferenceValue(STENCIL_VALUE_TRANSLUCENT)
	render.SetStencilCompareFunction(STENCIL_ALWAYS_FUNC)
	render.SetStencilPassOperation(STENCIL_REPLACE_OP)
	render.SetStencilFailOperation(STENCIL_KEEP_OP)
	render.SetStencilZFailOperation(STENCIL_KEEP_OP)

	render.OverrideColorWriteEnable(true, false)
	render.OverrideAlphaWriteEnable(true, false)
	render.OverrideDepthEnable(true, false)

	if already_in_3d then
		drawTranslucentStencilEntities()
	else
		cam.Start3D()
			drawTranslucentStencilEntities()
		cam.End3D()
	end

	render.MaterialOverrideByIndex(nil)
	render.OverrideDepthEnable(false, false)
	render.OverrideAlphaWriteEnable(false, false)
	render.OverrideColorWriteEnable(false, false)

	render.SetStencilCompareFunction(STENCIL_NOTEQUAL_FUNC)
	render.SetStencilPassOperation(STENCIL_KEEP_OP)
	render.SetStencilFailOperation(STENCIL_KEEP_OP)
	render.SetStencilZFailOperation(STENCIL_KEEP_OP)
end

local function beginOutlineStencilMask(already_in_3d)
	if pp_outlineTranslucentMask:GetBool() then
		drawTranslucentMaterialStencil(already_in_3d)
	else
		render.SetStencilEnable(false)
	end
end

local function endOutlineStencilMask()
	if pp_outlineTranslucentMask:GetBool() then
		render.SetStencilEnable(false)
	end
end

local function drawOutlineScreenQuad()
	render.SetMaterial(mat_outline)
	render.DrawScreenQuad()
end

local function drawOutlineQuadMaskedByTranslucency()
	beginOutlineStencilMask(false)
	drawOutlineScreenQuad()
	endOutlineStencilMask()
end

local function drawOutlineQuadMaskedByTranslucencyIn3DHook()
	beginOutlineStencilMask(true)
	cam.Start2D()
		drawOutlineScreenQuad()
	cam.End2D()
	endOutlineStencilMask()
end

local width, height = ScrW(), ScrH()

function render.DrawVlazedOutline(already_in_3d)
	width, height = ScrW(), ScrH()

	render.UpdateScreenEffectTexture()
	mat_outline:SetFloat("$c0_z", pp_outlineDepthNormalThreshold:GetFloat())
	mat_outline:SetFloat("$c0_y", pp_outlineScale:GetInt())
	mat_outline:SetFloat("$c0_x", pp_outlineDepthThreshold:GetFloat())
	mat_outline:SetFloat("$c0_w", pp_outlineDepthNormalThresholdScale:GetFloat())
	mat_outline:SetFloat("$c1_x", pp_outlineNormalThreshold:GetFloat())

	mat_outline:SetFloat("$c2_x", 1 / width)
	mat_outline:SetFloat("$c2_y", 1 / height)
	mat_outline:SetFloat("$c2_z", pp_outlineLuminanceThreshold:GetFloat())
	mat_outline:SetFloat("$c2_w", pp_outlineDebug:GetInt())

	-- TODO: Only calculate colors once after change
	mat_outline:SetFloat("$c3_x", pp_outlineColorRed:GetFloat() / 255)
	mat_outline:SetFloat("$c3_y", pp_outlineColorGreen:GetFloat() / 255)
	mat_outline:SetFloat("$c3_z", pp_outlineColorBlue:GetFloat() / 255)
	mat_outline:SetFloat("$c3_w", pp_outlineColorAlpha:GetFloat() / 255)

	if already_in_3d then
		drawOutlineQuadMaskedByTranslucencyIn3DHook()
	else
		drawOutlineQuadMaskedByTranslucency()
	end
end

local function removeOutlineHooks()
	hook.Remove("RenderScreenspaceEffects", "vlazed_outline_hook")
	hook.Remove("PreDrawTranslucentRenderables", "vlazed_outline_hook")
	render.SetStencilEnable(false)
end

local function enableOutlines()
	removeOutlineHooks()

	if not pp_outline:GetBool() then return end

	if pp_outlineBeforeTranslucent:GetBool() then
		hook.Add("PreDrawTranslucentRenderables", "vlazed_outline_hook", function(isDrawingDepth, isDrawingSkybox, isDraw3DSkybox)
			-- Avoid skybox/depth passes. Drawing the fullscreen quad during those passes can stamp the
			-- outline into reflections or skybox render targets.
			if isDrawingDepth or isDrawingSkybox or isDraw3DSkybox then return end
			render.DrawVlazedOutline(true)
		end)
	else
		hook.Add("RenderScreenspaceEffects", "vlazed_outline_hook", function()
			render.DrawVlazedOutline(false)
		end)
	end
end

cvars.AddChangeCallback("pp_vlazedoutline", function(cvar, old, new)
	enableOutlines()
end, "vlazed_outline_callback")

cvars.AddChangeCallback("pp_vlazedoutline_beforetranslucent", function(cvar, old, new)
	enableOutlines()
end, "vlazed_outline_hookmode_callback")

enableOutlines()

list.Set("PostProcess", "Outline (vlazed)", {

	icon = "gui/postprocess/vlazedoutline.png",
	convar = "pp_vlazedoutline",
	category = "#shaders_pp",

	cpanel = function(CPanel)
		---@cast CPanel ControlPanel

		CPanel:Help("Draw an outline over the scene. More customization than the Sobel shader!")

		local options = {
			pp_vlazedoutline_scale = "2",
			pp_vlazedoutline_depththreshold = "0.1",
			pp_vlazedoutline_depthnormalthreshold = "1.0",
			pp_vlazedoutline_depthnormalthresholdscale = "0.0",
			pp_vlazedoutline_normalthreshold = "1.59",
			pp_vlazedoutline_luminancethreshold = "0.85",
			pp_vlazedoutline_r = "0",
			pp_vlazedoutline_g = "0",
			pp_vlazedoutline_b = "0",
			pp_vlazedoutline_a = "255",
			pp_vlazedoutline_debug = "0",
			pp_vlazedoutline_translucentmask = "0",
			pp_vlazedoutline_beforetranslucent = "1",
			pp_vlazedoutline_translucentmask_distance = "0",
			pp_vlazedoutline_translucentmask_alpharef = "0.05",
		}
		CPanel:ToolPresets("vlazedoutline", options)

		CPanel:ColorPicker(
			"Color",
			"pp_vlazedoutline_r",
			"pp_vlazedoutline_g",
			"pp_vlazedoutline_b",
			"pp_vlazedoutline_a"
		)

		CPanel:CheckBox("Enable", "pp_vlazedoutline")
		CPanel:CheckBox("Debug", "pp_vlazedoutline_debug")
		CPanel:CheckBox("Before Translucent / Effects", "pp_vlazedoutline_beforetranslucent")

		CPanel:NumSlider("Scale", "pp_vlazedoutline_scale", 0, 10, 0)
		CPanel:NumSlider("Depth Threshold", "pp_vlazedoutline_depththreshold", 0, 1)
		CPanel:NumSlider("Depth Normal Threshold", "pp_vlazedoutline_depthnormalthreshold", 0, 1)
		CPanel:NumSlider("Depth Normal Threshold Scale", "pp_vlazedoutline_depthnormalthresholdscale", 0, 10)
		CPanel:NumSlider("Normal Threshold", "pp_vlazedoutline_normalthreshold", 0, 10)
		CPanel:NumSlider("Luminance Threshold", "pp_vlazedoutline_luminancethreshold", 0, 10)
		CPanel:NumSlider("Translucent Mask Distance", "pp_vlazedoutline_translucentmask_distance", 0, 32768, 0)
		CPanel:NumSlider("Translucent Mask Alpha Ref", "pp_vlazedoutline_translucentmask_alpharef", 0, 1, 2)
	end,
})
