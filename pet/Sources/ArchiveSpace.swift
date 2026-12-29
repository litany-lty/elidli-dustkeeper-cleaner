import Foundation
import Darwin

extension ArchiveFS {
    // Read the file ID and private allocation in the same lookup. A sparse
    // file, clone or unknown allocation must never inflate an expected gain.
    static func exclusive(_ path:String,_ file:ArchiveID)->Int64?{
        guard file.regular,file.links==1,file.allocated>=0 else{return nil}
        var attrs=attrlist()
        attrs.bitmapcount=UInt16(ATTR_BIT_MAP_COUNT)
        attrs.commonattr=attrgroup_t(ATTR_CMN_RETURNED_ATTRS | UInt32(ATTR_CMN_FILEID))
        attrs.forkattr=0x308
        var values=[UInt64](repeating:0,count:8)
        return values.withUnsafeMutableBytes{buf in
            guard getattrlist(path,&attrs,buf.baseAddress!,buf.count,UInt32(FSOPT_NOFOLLOW | FSOPT_ATTR_CMN_EXTENDED))==0,
                  buf.load(fromByteOffset:0,as:UInt32.self)==56,
                  buf.load(fromByteOffset:4,as:UInt32.self)==attrs.commonattr,
                  buf.load(fromByteOffset:20,as:UInt32.self)==attrs.forkattr,
                  buf.load(fromByteOffset:24,as:UInt64.self)==file.ino else{return nil}
            let amount=buf.load(fromByteOffset:32,as:Int64.self),clone=buf.load(fromByteOffset:40,as:UInt64.self)
            let flags=buf.load(fromByteOffset:48,as:UInt64.self)
            guard amount>=0,amount<=file.allocated,clone != 0,flags & 0x3c==0,flags & 0x40==0 || amount==0 else{return nil}
            return amount
        }
    }
}
