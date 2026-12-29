import Foundation
import Darwin

enum HubAccess:String,Codable,CaseIterable {
    case restricted="private",world="public"
    var label:String{self == .restricted ? "私有":"公开（开源）"}
    var audience:String{self == .restricted ? "只有你和获授权的人能读取。":"任何人都能看和下载。公开不等于授予开源许可。"}
}
struct HubOwner:Equatable,Codable {
    let login:String
    let id:Int64
    var valid:Bool{id>0 && login.range(of:#"^[A-Za-z0-9][A-Za-z0-9-]{0,38}$"#,options:.regularExpression) != nil && !login.hasSuffix("-") && !login.contains("--")}
}
struct HubTarget:Equatable,Codable {
    let owner:HubOwner
    let name:String
    let access:HubAccess
    var full:String{owner.login+"/"+name}
    var url:String{"https://github.com/"+full+".git"}
    var valid:Bool{
        owner.valid && name.range(of:#"^[a-zA-Z0-9_][a-zA-Z0-9._-]{0,99}$"#,options:.regularExpression) != nil &&
        !name.contains("..") && !name.hasSuffix(".") && !name.lowercased().hasSuffix(".git") &&
        !ArchiveEndpoint.credentialLike(name)
    }
}
struct HubDestination:Equatable,Codable {
    let target:HubTarget
    let id:Int64
    var valid:Bool{target.valid && id>0}
}
struct HubRecord:Decodable {
    let id:Int64
    let owner:HubOwner
    let name,full_name,visibility:String
    let isPrivate,archived,disabled,fork:Bool
    let permissions:Rights?
    struct Rights:Decodable{let push:Bool}
    enum CodingKeys:String,CodingKey{
        case id,owner,name,full_name,visibility,archived,disabled,fork,permissions
        case isPrivate="private"
    }
    func verify(_ t:HubTarget,checkWrite:Bool=true)throws->HubDestination{
        guard t.valid,id>0,owner==t.owner,name==t.name,full_name==t.full else{throw ArchiveIssue("账户或仓库名不匹配。请重新核对，未选用此仓库。")}
        guard isPrivate==(t.access == .restricted),visibility==t.access.rawValue else{
            throw ArchiveIssue("同名仓库的可见性与选择不符。没有修改权限，请换个名字或核对已有仓库。")
        }
        guard !fork,!disabled,!archived,(!checkWrite || permissions?.push==true) else{
            throw ArchiveIssue("无法核实写权限，或仓库已归档、停用或属于分叉。请换一个个人仓库。")
        }
        return HubDestination(target:t,id:id)
    }
}
enum HubRequest:Equatable {
    case account,inspect(HubTarget),create(HubTarget)
    var route:String{
        switch self{case .account:return "user";case .inspect(let t):return "repos/"+t.full;case .create:return "user/repos"}
    }
    var body:Data?{
        guard case .create(let t)=self else{return nil}
        return try? JSONSerialization.data(withJSONObject:["name":t.name,"private":t.access == .restricted,"auto_init":false])
    }
}
struct HubClient {
    typealias Transport=(HubRequest)throws->Data?
    let call:Transport
    init(_ call:@escaping Transport=HubCLI.run){self.call=call}
    func account()throws->HubOwner{
        guard let data=try call(.account),let owner=try? JSONDecoder().decode(HubOwner.self,from:data),owner.valid else{throw HubCLI.signIn}
        return owner
    }
    func lookup(_ target:HubTarget)throws->HubDestination?{
        guard target.valid,try account()==target.owner else{throw HubCLI.changed}
        guard let data=try call(.inspect(target)) else{return nil}
        guard let record=try? JSONDecoder().decode(HubRecord.self,from:data) else{throw HubCLI.uncertain}
        return try record.verify(target)
    }
    func recheck(_ expected:HubDestination)throws{
        guard expected.valid,try lookup(expected.target)==expected else{throw HubCLI.changed}
    }
    // The caller must present this exact snapshot before reaching the only POST.
    func create(_ target:HubTarget,confirmed:Bool,rights:Bool)throws->HubDestination{
        guard confirmed,target.valid,target.access == .restricted || rights else{throw ArchiveIssue.cancelled}
        guard try lookup(target)==nil else{throw ArchiveIssue("同名仓库已存在。没有重建或更改，请重新检查。")}
        guard try account()==target.owner else{throw HubCLI.changed}
        guard let data=try call(.create(target)),let result=try? JSONDecoder().decode(HubRecord.self,from:data) else{throw HubCLI.uncertain}
        let made=try result.verify(target,checkWrite:false)
        try recheck(made)
        return made
    }
}
enum HubCLI {
    static let signIn=ArchiveIssue("还没有连接到 GitHub。请完成官方登录，再检查账户。")
    static let uncertain=ArchiveIssue("未能确认仓库状态。建库请求可能已生效，请重新检查，避免重复创建。")
    static let changed=ArchiveIssue("账户、仓库或权限有变化，已停止。请返回重新核对。")
    static var tool:String?{
        ["/opt/homebrew/bin/gh","/usr/local/bin/gh","/opt/local/bin/gh"].first{
            guard FileManager.default.isExecutableFile(atPath:$0),
                  let st=try? ArchiveID.read(URL(fileURLWithPath:$0).resolvingSymlinksInPath().path) else{return false}
            return st.regular && (st.owner==getuid() || st.owner==0) && st.mode & 0o002==0
        }
    }
    static var config:String{NSHomeDirectory()+"/.config/gh"}
    static func run(_ request:HubRequest)throws->Data?{
        guard let tool else{throw ArchiveIssue("未安装 GitHub CLI。可先在网页建库，再使用已有仓库地址。")}
        let proc=Process(),out=Pipe(),err=Pipe(),stdin=Pipe()
        proc.executableURL=URL(fileURLWithPath:tool)
        proc.currentDirectoryURL=URL(fileURLWithPath:"/")
        proc.environment=["PATH":"/usr/bin:/bin","HOME":NSHomeDirectory(),"GH_HOST":"github.com","GH_CONFIG_DIR":config,
                          "GH_PROMPT_DISABLED":"1","GH_NO_UPDATE_NOTIFIER":"1","GH_NO_EXTENSION_UPDATE_NOTIFIER":"1","LC_ALL":"C","NO_COLOR":"1"]
        let fields=request == .account ? "{login,id}" : "{id,owner:{id:.owner.id,login:.owner.login},name,full_name,visibility,private,permissions:{push:.permissions.push},archived,disabled,fork}"
        let payload=request.body
        if case .create=request,payload==nil{throw uncertain}
        proc.arguments=["api","--hostname","github.com","--method",payload==nil ? "GET":"POST",request.route,"--jq",fields]+(payload==nil ? []:["--input","-"])
        proc.standardOutput=out;proc.standardError=err;proc.standardInput=stdin
        do{try proc.run()}catch{throw signIn}
        if let payload{try? stdin.fileHandleForWriting.write(contentsOf:payload)}
        try? stdin.fileHandleForWriting.close()
        let until=ProcessInfo.processInfo.systemUptime+16
        while proc.isRunning{
            if ProcessInfo.processInfo.systemUptime>=until{
                proc.terminate()
                throw payload != nil ? uncertain:ArchiveIssue("GitHub 连接超时。请检查网络后再试。")
            }
            Thread.sleep(forTimeInterval:0.035)
        }
        guard proc.terminationReason == .exit else{throw uncertain}
        if proc.terminationStatus != 0{
            let error=String(decoding:err.fileHandleForReading.readDataToEndOfFile().prefix(4096),as:UTF8.self)
            if case .inspect=request,error.contains("HTTP 404"){return nil}
            if error.contains("HTTP 422"){throw ArchiveIssue("这个名字已被使用或不合规，请重新检查。")}
            if error.contains("HTTP 403"){throw ArchiveIssue("GitHub 暂不允许此操作，请检查账户权限或稍后再试。")}
            if error.contains("HTTP 401") || error.contains("auth login"){throw signIn}
            throw payload==nil ? ArchiveIssue("暂时连不上 GitHub，请检查网络和登录状态。"):uncertain
        }
        let result=out.fileHandleForReading.readDataToEndOfFile()
        guard !result.isEmpty,result.count<=8192 else{throw uncertain}
        return result
    }
}

extension HubClient {
    func existingPrivate(_ name:String,expected:HubDestination?)throws->HubDestination{
        if let expected,expected.target.name==name,expected.target.access == .restricted{
            try recheck(expected)
            return expected
        }
        let target=HubTarget(owner:try account(),name:name,access:.restricted)
        guard target.valid,let destination=try lookup(target),destination.target.access == .restricted else{
            throw ArchiveIssue("请填写已有的个人私有仓库名，不会自动新建仓库。")
        }
        return destination
    }
}
