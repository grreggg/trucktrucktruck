local sdkURL = "https://cdn.luaprotect.dev/sdk/LeQI6xsWYv6mdXEI"
local keyURL = "https://key.luaprotect.dev/a5f5fd/0af5f9"
local player = game:GetService("Players").LocalPlayer
local host = player:WaitForChild("PlayerGui", 12)
if not host then return warn("Level could not open PlayerGui.") end
if host:FindFirstChild("LevelKeyWindow") then return end

local function make(kind, parent, props)
    local item = Instance.new(kind)
    for k,v in pairs(props) do item[k] = v end
    item.Parent = parent
    return item
end
local function round(item, r)
    make("UICorner", item, {CornerRadius=UDim.new(0,r)})
end
local rgb = Color3.fromRGB
local white, muted, violet = rgb(248,247,255), rgb(189,186,208), rgb(186,161,255)
local screen = make("ScreenGui", host, {Name="LevelKeyWindow", DisplayOrder=105, ResetOnSpawn=false})
local panel = make("Frame", screen, {Size=UDim2.fromOffset(422,352), AnchorPoint=Vector2.new(.5,.5),
    Position=UDim2.fromScale(.5,.5), BackgroundColor3=rgb(23,22,33), BorderSizePixel=0})
round(panel,18)
make("UIStroke",panel,{Color=rgb(71,65,95)})
local scale = make("UIScale",panel,{Scale=1})
local function resize()
    local size=screen.AbsoluteSize
    scale.Scale=math.clamp(math.min((size.X-24)/422,(size.Y-20)/352),.3,1)
end
screen:GetPropertyChangedSignal("AbsoluteSize"):Connect(resize)
resize()
local function text(kind,x,y,w,h,label,size,color,bg)
    local item=make(kind,panel,{
        Position=UDim2.fromOffset(x,y),Size=UDim2.fromOffset(w,h),
        BackgroundTransparency=bg and 0 or 1, BackgroundColor3=bg or white,
        BorderSizePixel=0, Font=kind=="TextButton" and Enum.Font.GothamBold or Enum.Font.Gotham,
        Text=label,TextColor3=color,TextSize=size, TextWrapped=kind=="TextLabel",
        TextXAlignment=kind=="TextButton" and Enum.TextXAlignment.Center or Enum.TextXAlignment.Left
    })
    if bg then round(item,10) end
    if kind=="TextBox" then
        item.ClearTextOnFocus=false
        make("UIPadding",item,{PaddingLeft=UDim.new(0,10),PaddingRight=UDim.new(0,10)})
    end
    return item
end
text("TextLabel",24,16,320,20,"L E V E L    /    TRUCK DRIVER",12,violet).Font=Enum.Font.GothamBold
local close=text("TextButton",373,9,40,40,"×",23,muted)
text("TextLabel",24,44,370,36,"Enter your key",26,white).Font=Enum.Font.GothamBold
text("TextLabel",24,85,376,22,"Need a 24-hour key? Copy the link and open it in a browser.",13,muted)
local link=text("TextBox",24,114,262,38,keyURL,12,violet,rgb(34,32,49))
link.TextEditable=false
local get=text("TextButton",294,114,104,38,"Get Key",14,white,rgb(69,56,103))
local input=text("TextBox",24,166,374,46,"",16,white,rgb(14,14,23))
input.PlaceholderText="Paste your Level key"
input.PlaceholderColor3=muted
local stroke=make("UIStroke",input,{ApplyStrokeMode=Enum.ApplyStrokeMode.Border,Color=rgb(74,70,96)})
input.Focused:Connect(function() stroke.Color=violet end)
input.FocusLost:Connect(function() stroke.Color=rgb(74,70,96) end)
local remember=text("TextButton",24,214,374,32,"[  ]  Remember on this device",13,muted)
remember.TextXAlignment=Enum.TextXAlignment.Left
local verify=text("TextButton",24,249,374,46,"Verify Key",16,white,rgb(109,73,214))
local status=text("TextLabel",24,300,374,44,"",13,muted)
local busy,save,keys=false,false,nil
local function show(msg,err)
    if not screen.Parent then return end
    status.Text=msg
    status.TextColor3=err and rgb(255,155,156) or muted
end
local function ready(msg)
    if not screen.Parent then return end
    busy=false
    input.TextEditable=true
    verify.Text="Verify Key"
    show(msg,true)
end
remember.Activated:Connect(function()
    if busy then return end
    save=not save
    remember.Text=(save and "[x]" or "[  ]").."  Remember on this device"
    remember.TextColor3=save and violet or muted
end)
close.Activated:Connect(function() screen:Destroy() end)
get.Activated:Connect(function()
    local ok,copied=pcall(function()
        if keys and keys.Link==keyURL then return keys:CopyLink() end
        if setclipboard then setclipboard(keyURL) return true end
        return false
    end)
    if ok and copied then show("Link copied. Open it in your browser, then paste the key above.")
    else show("Copy the web address shown above into your browser.",true) end
end)
local messages={
    expired="Key expired. Use Get Key to request a new one.",
    not_found="Key not found. Paste your key or use Get Key.",
    wrong_script="That key belongs to another script. Get a Level key.",
    revoked="This key was revoked. Contact Level support.",
    paused="This key is paused. Contact Level support.",
    script_unavailable="Level is unavailable. Try again later.",
    network="Cannot reach LuaProtect. Check your connection and retry."
}
local function submit(auto)
    if busy or not screen.Parent then return end
    local key=input.Text:match("^%s*(.-)%s*$")
    if not auto and (key=="" or key=="YOUR_KEY_HERE") then
        return ready("Use Get Key, then paste the key you receive.")
    end
    busy=true
    input.TextEditable=false
    verify.Text="Checking…"
    show("Connecting to LuaProtect…")
    if not keys then
        local ok,source=pcall(function() return game:HttpGet(sdkURL) end)
        if not screen.Parent then return end
        if not ok or type(source)~="string" or source=="" then
            return ready("LuaProtect SDK download failed. Try again later.")
        end
        -- Only repair the known literal newline in Changelog:Print.
        -- An already corrected SDK passes through unchanged.
        source=source:gsub('title %.%. "\r?\n" %.%. e%.Text', 'title .. "\\n" .. e.Text', 1)
        if type(loadstring)~="function" then return ready("This runtime cannot compile the LuaProtect SDK.") end
        local compiled,build=pcall(loadstring,source)
        if not compiled or type(build)~="function" then return ready("LuaProtect SDK syntax error. Contact Level support.") end
        local started,sdk=pcall(build)
        if not screen.Parent then return end
        if not started or type(sdk)~="table" or type(sdk.Keys)~="table"
            or type(sdk.Keys.Check)~="function" or type(sdk.Keys.Load)~="function" then
            return ready("LuaProtect SDK initialization failed. Contact Level support.")
        end
        keys=sdk.Keys
    end
    if auto then
        local ok,saved=pcall(function() return keys:Saved() end)
        if not screen.Parent then return end
        if not ok or type(saved)~="string" or saved=="" or saved=="YOUR_KEY_HERE" then
            ready("")
            return show("Get a key or paste an existing one to continue.")
        end
        key=saved
        show("Checking saved key…")
    end
    local ok,result=pcall(function() return keys:Check(key) end)
    if not screen.Parent then return end
    if not ok or type(result)~="table" then return ready(messages.network) end
    if result.Valid~=true then return ready(messages[result.Status] or "Key check failed. Try again later.") end
    if save and not auto then
        local stored,done=pcall(function() return keys:Save(key) end)
        if not stored or not done then warn("Level could not remember the key on this device.") end
    end
    if not screen.Parent then return end
    input.Text=""
    verify.Text="Starting Level…"
    show("Key verified. Starting the protected script…")
    local started,value=pcall(function() return keys:Load(key) end)
    if not screen.Parent then return end
    if not started or value==false then return ready("Key verified, but Level failed to start. Check the console.") end
    screen:Destroy()
end
verify.Activated:Connect(function() submit(false) end)
input.FocusLost:Connect(function(enter) if enter then submit(false) end end)
task.spawn(submit,true)
