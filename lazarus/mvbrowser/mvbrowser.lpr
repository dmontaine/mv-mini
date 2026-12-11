{ mvbrowser -- a Lazarus window onto an MV Mini database: the files, their records, and each
  record's fields by their dictionary names, through the dictionary's conversions.  Edit a
  value and Save (under the record's lock), add or delete records.  See mainform.pas. }
program mvbrowser;

{$mode objfpc}{$H+}

uses
  {$IFDEF UNIX}cthreads,{$ENDIF}
  Interfaces, Forms, MainForm;

begin
  RequireDerivedFormResource := True;
  Application.Title := 'MV Mini browser';
  Application.Scaled := True;
  Application.Initialize;
  Application.CreateForm(TBrowserForm, BrowserForm);
  Application.Run;
end.
