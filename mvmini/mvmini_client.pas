{ This file was automatically created by Lazarus. Do not edit!
  This source is only used to compile and install the package.
 }

unit mvmini_client;

{$warn 5023 off : no warning about unused units}
interface

uses
  MvMini, MvTls, MvStore, MvEngine, MvProto, MvExt, MvLua, MvTlsServer, 
  MvServe, MvEmbedded, MvBTree, MvKeyMap, MvSaved, LazarusPackageIntf;

implementation

procedure Register;
begin
end;

initialization
  RegisterPackage('mvmini_client', @Register);
end.
