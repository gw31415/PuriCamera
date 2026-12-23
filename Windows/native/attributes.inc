HRESULT STDMETHODCALLTYPE GetItem(REFGUID guidKey, PROPVARIANT *pValue) override {
    return attrs->GetItem(guidKey, pValue);
}
HRESULT STDMETHODCALLTYPE GetItemType(REFGUID guidKey, MF_ATTRIBUTE_TYPE *pType) override {
    return attrs->GetItemType(guidKey, pType);
}
HRESULT STDMETHODCALLTYPE CompareItem(REFGUID guidKey, REFPROPVARIANT Value, BOOL *pbResult) override {
    return attrs->CompareItem(guidKey, Value, pbResult);
}
HRESULT STDMETHODCALLTYPE Compare(IMFAttributes *pTheirs, MF_ATTRIBUTES_MATCH_TYPE MatchType,
                                  BOOL *pbResult) override {
    return attrs->Compare(pTheirs, MatchType, pbResult);
}
HRESULT STDMETHODCALLTYPE GetUINT32(REFGUID guidKey, UINT32 *punValue) override {
    return attrs->GetUINT32(guidKey, punValue);
}
HRESULT STDMETHODCALLTYPE GetUINT64(REFGUID guidKey, UINT64 *punValue) override {
    return attrs->GetUINT64(guidKey, punValue);
}
HRESULT STDMETHODCALLTYPE GetDouble(REFGUID guidKey, double *pfValue) override {
    return attrs->GetDouble(guidKey, pfValue);
}
HRESULT STDMETHODCALLTYPE GetGUID(REFGUID guidKey, GUID *pguidValue) override {
    return attrs->GetGUID(guidKey, pguidValue);
}
HRESULT STDMETHODCALLTYPE GetStringLength(REFGUID guidKey, UINT32 *pcchLength) override {
    return attrs->GetStringLength(guidKey, pcchLength);
}
HRESULT STDMETHODCALLTYPE GetString(REFGUID guidKey, LPWSTR pwszValue, UINT32 cchBufSize,
                                    UINT32 *pcchLength) override {
    return attrs->GetString(guidKey, pwszValue, cchBufSize, pcchLength);
}
HRESULT STDMETHODCALLTYPE GetAllocatedString(REFGUID guidKey, LPWSTR *ppwszValue,
                                             UINT32 *pcchLength) override {
    return attrs->GetAllocatedString(guidKey, ppwszValue, pcchLength);
}
HRESULT STDMETHODCALLTYPE GetBlobSize(REFGUID guidKey, UINT32 *pcbBlobSize) override {
    return attrs->GetBlobSize(guidKey, pcbBlobSize);
}
HRESULT STDMETHODCALLTYPE GetBlob(REFGUID guidKey, UINT8 *pBuf, UINT32 cbBufSize,
                                  UINT32 *pcbBlobSize) override {
    return attrs->GetBlob(guidKey, pBuf, cbBufSize, pcbBlobSize);
}
HRESULT STDMETHODCALLTYPE GetAllocatedBlob(REFGUID guidKey, UINT8 **ppBuf, UINT32 *pcbSize) override {
    return attrs->GetAllocatedBlob(guidKey, ppBuf, pcbSize);
}
HRESULT STDMETHODCALLTYPE GetUnknown(REFGUID guidKey, REFIID riid, LPVOID *ppv) override {
    return attrs->GetUnknown(guidKey, riid, ppv);
}
HRESULT STDMETHODCALLTYPE SetItem(REFGUID guidKey, REFPROPVARIANT Value) override {
    return attrs->SetItem(guidKey, Value);
}
HRESULT STDMETHODCALLTYPE DeleteItem(REFGUID guidKey) override {
    return attrs->DeleteItem(guidKey);
}
HRESULT STDMETHODCALLTYPE DeleteAllItems() override {
    return attrs->DeleteAllItems();
}
HRESULT STDMETHODCALLTYPE SetUINT32(REFGUID guidKey, UINT32 unValue) override {
    return attrs->SetUINT32(guidKey, unValue);
}
HRESULT STDMETHODCALLTYPE SetUINT64(REFGUID guidKey, UINT64 unValue) override {
    return attrs->SetUINT64(guidKey, unValue);
}
HRESULT STDMETHODCALLTYPE SetDouble(REFGUID guidKey, double fValue) override {
    return attrs->SetDouble(guidKey, fValue);
}
HRESULT STDMETHODCALLTYPE SetGUID(REFGUID guidKey, REFGUID guidValue) override {
    return attrs->SetGUID(guidKey, guidValue);
}
HRESULT STDMETHODCALLTYPE SetString(REFGUID guidKey, LPCWSTR wszValue) override {
    return attrs->SetString(guidKey, wszValue);
}
HRESULT STDMETHODCALLTYPE SetBlob(REFGUID guidKey, const UINT8 *pBuf, UINT32 cbBufSize) override {
    return attrs->SetBlob(guidKey, pBuf, cbBufSize);
}
HRESULT STDMETHODCALLTYPE SetUnknown(REFGUID guidKey, IUnknown *pUnknown) override {
    return attrs->SetUnknown(guidKey, pUnknown);
}
HRESULT STDMETHODCALLTYPE LockStore() override {
    return attrs->LockStore();
}
HRESULT STDMETHODCALLTYPE UnlockStore() override {
    return attrs->UnlockStore();
}
HRESULT STDMETHODCALLTYPE GetCount(UINT32 *pcItems) override {
    return attrs->GetCount(pcItems);
}
HRESULT STDMETHODCALLTYPE GetItemByIndex(UINT32 unIndex, GUID *pguidKey, PROPVARIANT *pValue) override {
    return attrs->GetItemByIndex(unIndex, pguidKey, pValue);
}
HRESULT STDMETHODCALLTYPE CopyAllItems(IMFAttributes *pDest) override {
    return attrs->CopyAllItems(pDest);
}
